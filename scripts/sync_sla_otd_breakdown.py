#!/usr/bin/env python3
"""
SLA > Trends > On-Time Delivery: facility and city breakdown (RO / Locks / Spares / Refresh)
-> public.sla_otd_breakdown_weekly.

One row per (product, week, dim, dim_key): dim = 'facility' (dispatch warehouse) or 'city' (delivery
city). Only raw counts are stored; the portal derives every ratio after summing.

Source = the SAME saved Jarvis queries and the SAME counting rules as the portal's existing overall
on-time metric, so these rows add up to it (checked by the reconcile printout every run):
  ro      Jarvis 540408  rows of net requests, bucketed by PROMISED-delivery week
  locks   Jarvis 559060  same
  spares  Jarvis 578703  distinct orders, bucketed by ORDER week
  refresh Jarvis 579905  same
The SQL is not copied here: each run fetches the saved query's current text and runs it, so editing
a query in Jarvis changes this table too. RO/Locks hardcode "created in the last 30 days", which is
too short for 4 complete weeks + the current one, so that literal is widened (the script fails
loudly if the literal ever changes). Spares/Refresh take a {{ Date Range }} we fill in.

Per row counts:
  delivered      orders delivered (the on-time denominator, same as the existing metric)
  on_time        of those, delivered on/before the promise
  open_not_due   not delivered yet, promise date not reached  (the "planned" orders)
  open_overdue   not delivered, promise date already passed
  open_no_promise  RO/Locks only: not delivered and no promised date assigned yet. They can't sit in a
                   promised week, so they are bucketed by ORDER week instead.
Cancelled / returned / undelivered orders are excluded.

RO/Locks saved queries only return the facility for DELIVERED dockets, so for undelivered orders the
facility is looked up separately from ORDERXSKU__HOURLY__FACTS (fill_open_order_facilities). Orders that
still have none sit under facility 'UNASSIGNED' (shown in the portal as 'Facility not mapped').

Window: the current Monday-week plus the 4 before it. Older weeks already in the table are left alone,
so history accumulates. Jarvis is VPN-gated, so this runs on a VPN laptop (launchd), not Actions.

Env: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, REDASH_API_KEY (or ~/.uc-claude/redash-api-key).

  python3 scripts/sync_sla_otd_breakdown.py             # sync
  python3 scripts/sync_sla_otd_breakdown.py --dry-run   # query + reconcile, no write
  python3 scripts/sync_sla_otd_breakdown.py --cache-dir DIR  # dev: reuse DIR/res_<queryid>.json
"""
import concurrent.futures
import datetime
import json
import os
import re
import sys
import time
from collections import defaultdict

import requests

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from sop_common import REQUEST_TIMEOUT, supabase_config, upsert  # noqa: E402

REDASH_URL = "https://jarvis.urbancompany.com"
QUERIES = {"ro": 540408, "locks": 559060, "spares": 578703, "refresh": 579905}
LOOKBACK_DAYS = 49
WEEKS_BACK = 4  # complete weeks kept in the window, on top of the current one
MIN_ROWS = {"ro": 100, "locks": 20, "spares": 100, "refresh": 50}  # per-product floor on aggregated rows


def redash_session():
    key = os.environ.get("REDASH_API_KEY")
    if not key:
        path = os.path.expanduser("~/.uc-claude/redash-api-key")
        if os.path.exists(path):
            key = open(path).read().strip()
    if not key:
        sys.exit("Missing REDASH_API_KEY (or ~/.uc-claude/redash-api-key).")
    s = requests.Session()
    s.headers["Authorization"] = f"Key {key}"
    return s


def run_query(product, cache_dir=None):
    qid = QUERIES[product]
    if cache_dir:
        rows = json.load(open(os.path.join(cache_dir, f"res_{qid}.json")))
        if product in ("ro", "locks"):
            s = redash_session()
            ds = s.get(f"{REDASH_URL}/api/queries/{qid}", timeout=60).json()["data_source_id"]
            fill_open_order_facilities(s, ds, rows, product)
        return rows
    s = redash_session()
    q = s.get(f"{REDASH_URL}/api/queries/{qid}", timeout=60)
    q.raise_for_status()
    q = q.json()
    sql = q["query"]
    today = datetime.date.today()
    if product in ("ro", "locks"):
        if "current_Date - 30" not in sql:
            sys.exit(f"Query {qid} no longer contains 'current_Date - 30'; check its date filter before syncing.")
        sql = sql.replace("current_Date - 30", f"current_Date - {LOOKBACK_DAYS}")
    else:
        start = (today - datetime.timedelta(days=LOOKBACK_DAYS)).isoformat()
        sql = sql.replace("{{ Date Range.start}}", start).replace("{{ Date Range.end}}", today.isoformat())
        if "{{" in re.sub(r"--.*", "", sql):
            sys.exit(f"Query {qid} has a parameter this script doesn't fill in.")
    print(f"[{product}] query {qid} '{q.get('name')}', last edited {q.get('updated_at')}", flush=True)
    rows = run_sql(s, q["data_source_id"], sql, product)
    if product in ("ro", "locks"):
        fill_open_order_facilities(s, q["data_source_id"], rows, product)
    return rows


def run_sql(s, data_source_id, sql, label):
    r = s.post(f"{REDASH_URL}/api/query_results",
               json={"data_source_id": data_source_id, "query": sql, "max_age": 0}, timeout=60)
    r.raise_for_status()
    body = r.json()
    if "job" in body:
        job_id = body["job"]["id"]
        for _ in range(360):  # 18 min ceiling
            job = s.get(f"{REDASH_URL}/api/jobs/{job_id}", timeout=30).json()["job"]
            if job["status"] == 3:
                body = s.get(f"{REDASH_URL}/api/query_results/{job['query_result_id']}", timeout=300).json()
                break
            if job["status"] in (4, 5):
                sys.exit(f"[{label}] Jarvis query failed: {job.get('error')}")
            time.sleep(3)
        else:
            sys.exit(f"[{label}] Jarvis query timed out.")
    return body["query_result"]["data"]["rows"]


def fill_open_order_facilities(s, data_source_id, rows, product):
    """The RO/Locks saved queries only join FACILITYCODE from DELIVERED dockets, so every undelivered
    order comes back with WAREHOUSE = null even though its dispatch facility is on every status row of
    ORDERXSKU__HOURLY__FACTS. Look those orders up and fill WAREHOUSE in place."""
    ids = sorted({r["SOURCE_ORDER_ID"] for r in rows
                  if not r.get("WAREHOUSE") and r.get("SOURCE_ORDER_ID") and r.get("NET_STATUS") == "native_net_request"})
    if not ids:
        return
    if not all(re.fullmatch(r"[A-Za-z0-9_-]+", i) for i in ids):
        sys.exit(f"[{product}] unexpected characters in an order id; refusing to build the facility lookup.")
    fac = {}
    for i in range(0, len(ids), 400):
        in_list = ",".join(f"'{x}'" for x in ids[i:i + 400])
        sql = ("select ORDER_ID, MAX(FACILITYCODE) as FACILITYCODE from PUBLIC.ORDERXSKU__HOURLY__FACTS "
               f"where ORDER_ID in ({in_list}) and FACILITYCODE is not null group by ORDER_ID")
        for r in run_sql(s, data_source_id, sql, f"{product} facility lookup"):
            fac[r["ORDER_ID"]] = r["FACILITYCODE"]
    filled = 0
    for r in rows:
        if not r.get("WAREHOUSE") and r.get("SOURCE_ORDER_ID") in fac:
            r["WAREHOUSE"] = fac[r["SOURCE_ORDER_ID"]]
            filled += 1
    print(f"[{product}] facility lookup: {len(ids)} order(s) without one -> found for {len(fac)}, filled {filled} row(s).", flush=True)


def city_label(raw):
    """'city_delhi_v2' / 'Delhi NCR' / 'Bangalore' -> one display name per city."""
    if not raw:
        return "Unknown"
    c = re.sub(r"^city_|_v2$", "", str(raw).strip().lower()).replace("_", " ").strip()
    if c in ("delhi ncr", "delhi"):
        return "Delhi"
    return c.title()


def iso_week(week_start):
    return datetime.date.fromisoformat(week_start).isocalendar()[1]


DELAY_CAP = 15  # delay_days is capped here; 15 means "15 or more days late"


def late_days(delivered, promised):
    """Whole days from the promised date to the delivered date (both 'YYYY-MM-DD...' strings); the same
    date-level comparison the saved queries use to decide on time vs late."""
    try:
        return (datetime.date.fromisoformat(str(delivered)[:10]) - datetime.date.fromisoformat(str(promised)[:10])).days
    except ValueError:
        return None


def aggregate(product, rows, week_keys, today, delay_acc=None, order_acc=None):
    """-> {(week_start, dim, dim_key): [delivered, on_time, open_not_due, open_overdue, open_no_promise]}

    If delay_acc is given it is also filled with {(week_start, city, delay_days): delivered orders}, for the
    SAME delivered orders counted above: delay_days 0 = on time, 1..DELAY_CAP = days after the promise.
    If order_acc (a list) is given, it also receives one dict per delivered line (the order ids behind those counts)."""
    acc = defaultdict(lambda: [0, 0, 0, 0, 0])
    seen = set()
    for r in rows:
        if product in ("ro", "locks"):
            if r.get("NET_STATUS") != "native_net_request":
                continue
            no_promise = not r.get("PROMISED_DELIVERY_WEEK")
            week = (r.get("SALE_WEEK") if no_promise else r["PROMISED_DELIVERY_WEEK"])
            if not week:
                continue
            week = week[:10]
            fac = r.get("WAREHOUSE") or "UNASSIGNED"
            city = city_label(r.get("CITY"))
            delay = None
            if r.get("PRODUCT_DELIVERED") == "yes":
                on_time_flag = r.get("ON_TIME_DELIVERY") == "on time delivery"
                slot = (0, 1 if on_time_flag else None)
                delay = 0 if on_time_flag else late_days(r.get("PRODUCT_DELIVERY_TIME"), r.get("DELIVERY_ESTIMATE"))
            elif no_promise:
                slot = (4, None)
            else:
                slot = (3, None) if r.get("ON_TIME_DELIVERY") == "late delivery" else (2, None)
            if no_promise and slot[0] != 4:
                continue
        else:
            code = r.get("DISPLAYORDERCODE")
            if code in seen or not r.get("ORDER_WEEK"):
                continue
            seen.add(code)
            week = r["ORDER_WEEK"].replace(" ", "-")[:10]
            fac = r.get("WH") or "UNASSIGNED"
            city = city_label(r.get("CITY"))
            status = r.get("CURRENT_STATUS")
            delay = None
            if status == "delivered":
                if r.get("ON_TIME_DELIVERY") not in ("0", "1"):
                    continue
                slot = (0, 1 if r["ON_TIME_DELIVERY"] == "1" else None)
                if r["ON_TIME_DELIVERY"] == "1":
                    delay = 0
                else:
                    delay = r.get("DELIVERY_DELAY")
                    delay = int(delay) if delay not in (None, "") else late_days(r.get("DELIVERED_DATE2"), r.get("DELIVERY_RANGE"))
            elif status in ("cancelled", "undelivered", "return"):
                continue
            else:
                promised = (r.get("DELIVERY_RANGE") or "")[:10]
                slot = (3, None) if promised and promised < today.isoformat() else (2, None)
        if week not in week_keys:
            continue
        if delay_acc is not None and slot[0] == 0:
            # a late order whose delay can't be worked out is counted as 1 day late rather than dropped,
            # so the city totals still tie to delivered / on_time above
            d = 0 if slot[1] else min(max(delay or 1, 1), DELAY_CAP)
            delay_acc[(week, city, d)] += 1
            if order_acc is not None:
                if product in ("ro", "locks"):
                    oid, dock, lsp, sku = r.get("SOURCE_ORDER_ID"), r.get("DOCKET_NO"), r.get("DSP_CODE"), r.get("SKU_NAME")
                    created, promised, delivered = r.get("ROOT_CREATED_AT"), r.get("DELIVERY_ESTIMATE"), r.get("PRODUCT_DELIVERY_TIME")
                else:
                    oid, dock, lsp, sku = r.get("DISPLAYORDERCODE"), r.get("DOCKET_NO"), r.get("DSP_CODE"), r.get("SKU_NAME")
                    created, promised, delivered = r.get("DISPLAYORDERDATETIME_IST"), r.get("DELIVERY_RANGE"), r.get("DELIVERED_DATE2")
                order_acc.append({"product": product, "week_start": week, "city": city, "order_id": oid or "",
                                  "docket_no": dock or "", "lsp": lsp or "", "sku": sku or "", "facility": fac,
                                  "created_on": str(created)[:10] if created else None,
                                  "promised_on": str(promised)[:10] if promised else None,
                                  "delivered_on": str(delivered)[:10] if delivered else None,
                                  "delay_days": 0 if slot[1] else max(delay or 1, 1)})
        for dim, key in (("facility", fac), ("city", city)):
            a = acc[(week, dim, key)]
            a[slot[0]] += 1
            if slot[0] == 0 and slot[1]:
                a[1] += 1
    return acc


def existing_totals(product, supabase_url, key, weeks):
    """Overall delivered/on_time per week from the tables the portal already shows."""
    h = {"apikey": key, "Authorization": f"Bearer {key}"}
    if product in ("ro", "locks"):
        q = f"{supabase_url}/rest/v1/sla_trend_weekly?select=week_start,orders,on_time&product=eq.{product}&week_start=gte.{min(weeks)}&limit=2000"
    else:
        q = f"{supabase_url}/rest/v1/health_sla_kit_weekly?select=week_start,orders,on_time&product=eq.{product}&tier=eq.pan&week_start=gte.{min(weeks)}&limit=2000"
    out = defaultdict(lambda: [0, 0])
    for r in requests.get(q, headers=h, timeout=REQUEST_TIMEOUT).json():
        out[r["week_start"]][0] += r["orders"]
        out[r["week_start"]][1] += r["on_time"]
    return out


def main():
    dry_run = "--dry-run" in sys.argv
    cache_dir = sys.argv[sys.argv.index("--cache-dir") + 1] if "--cache-dir" in sys.argv else None
    today = datetime.date.today()
    monday = today - datetime.timedelta(days=today.weekday())
    weeks = [(monday - datetime.timedelta(days=7 * i)).isoformat() for i in range(WEEKS_BACK + 1)]
    week_keys = set(weeks)
    synced_at = datetime.datetime.now(datetime.timezone.utc).isoformat()

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(QUERIES)) as ex:
        futures = {p: ex.submit(run_query, p, cache_dir) for p in QUERIES}
        raw = {p: f.result() for p, f in futures.items()}

    supabase_url, key = supabase_config()
    out_rows = []
    delay_rows = []
    order_rows = []
    for product in QUERIES:
        delay_acc = defaultdict(int)
        order_acc = []
        acc = aggregate(product, raw[product], week_keys, today, delay_acc, order_acc)
        if len(order_acc) != sum(delay_acc.values()):
            sys.exit(f"[{product}] order-id rows ({len(order_acc)}) don't match delivered counts ({sum(delay_acc.values())}).")
        seen_keys = defaultdict(int)
        for o in order_acc:  # line = nth repeat of the same order/docket/sku, so every row has a unique key
            k = (o["week_start"], o["order_id"], o["docket_no"], o["sku"])
            seen_keys[k] += 1
            o["line"] = seen_keys[k]
            o["synced_at"] = synced_at
        order_rows.extend(order_acc)
        for (week, city, d), n in delay_acc.items():
            delay_rows.append({"product": product, "week_start": week, "city": city, "delay_days": d,
                               "orders": n, "synced_at": synced_at})
        for (wk, dm, ck), v in acc.items():  # city delay rows must tie to the city breakdown above
            if dm != "city":
                continue
            tot = sum(n for (w2, c2, d2), n in delay_acc.items() if w2 == wk and c2 == ck)
            ot = sum(n for (w2, c2, d2), n in delay_acc.items() if w2 == wk and c2 == ck and d2 == 0)
            if (tot, ot) != (v[0], v[1]):
                sys.exit(f"[{product}] city delay rows don't tie to the breakdown for {ck} {wk}: "
                         f"{tot}/{ot} vs {v[0]}/{v[1]}")
        if len(acc) < MIN_ROWS[product]:
            sys.exit(f"[{product}] only {len(acc)} aggregated rows (< {MIN_ROWS[product]}); refusing to write anything.")
        for (week, dim, dim_key), (deliv, ontime, not_due, overdue, no_promise) in acc.items():
            out_rows.append({"product": product, "week_start": week, "week_no": iso_week(week), "dim": dim,
                             "dim_key": dim_key, "delivered": deliv, "on_time": ontime,
                             "open_not_due": not_due, "open_overdue": overdue,
                             "open_no_promise": no_promise, "synced_at": synced_at})
        # Reconcile the facility dimension against what the portal already shows overall.
        ex_tot = existing_totals(product, supabase_url, key, weeks)
        print(f"\n[{product}] {len(raw[product])} result rows -> {len(acc)} aggregated rows. Reconcile (facility dim sum vs portal overall):")
        for w in sorted(weeks):
            mine = [sum(v[i] for (wk, d, _), v in acc.items() if wk == w and d == "facility") for i in range(5)]
            e = ex_tot.get(w)
            tag = "" if not e else ("  OK" if (e[0], e[1]) == (mine[0], mine[1]) else f"  portal={e[0]}/{e[1]}")
            print(f"  {w}  delivered={mine[0]:<6} on_time={mine[1]:<6} open_not_due={mine[2]:<5} open_overdue={mine[3]:<5} no_promise={mine[4]:<5}{tag}")

    print(f"\n{len(out_rows)} breakdown row(s) + {len(delay_rows)} city-delay row(s) + {len(order_rows)} order row(s) to write.")
    if dry_run:
        print("(dry run, nothing written)")
        return
    for i in range(0, len(out_rows), 500):
        upsert(supabase_url, key, "sla_otd_breakdown_weekly", out_rows[i:i + 500], "product,week_start,dim,dim_key")
    # The city-delay table is newer than the breakdown one: if it hasn't been created yet, say so and
    # skip it rather than fail a run whose main output is already written.
    hdr = {"apikey": key, "Authorization": f"Bearer {key}"}
    delay_ok = requests.get(f"{supabase_url}/rest/v1/sla_otd_city_delay_weekly?select=id&limit=1",
                            headers=hdr, timeout=REQUEST_TIMEOUT).ok
    if not delay_ok:
        print("WARNING: table sla_otd_city_delay_weekly doesn't exist yet (see schema.sql); skipping city-delay rows.",
              file=sys.stderr)
        delay_rows = []
    orders_ok = requests.get(f"{supabase_url}/rest/v1/sla_otd_city_orders?select=id&limit=1",
                             headers=hdr, timeout=REQUEST_TIMEOUT).ok
    if not orders_ok:
        print("WARNING: table sla_otd_city_orders doesn't exist yet (see schema.sql); skipping order-id rows.",
              file=sys.stderr)
        order_rows = []
    for i in range(0, len(order_rows), 500):
        upsert(supabase_url, key, "sla_otd_city_orders", order_rows[i:i + 500], "product,week_start,order_id,docket_no,sku,line")
    for i in range(0, len(delay_rows), 500):
        upsert(supabase_url, key, "sla_otd_city_delay_weekly", delay_rows[i:i + 500], "product,week_start,city,delay_days")
    # drop in-window rows this run didn't produce (e.g. a facility that no longer appears)
    for product in QUERIES:
        d = requests.delete(f"{supabase_url}/rest/v1/sla_otd_breakdown_weekly",
                            headers={"apikey": key, "Authorization": f"Bearer {key}"},
                            params={"product": f"eq.{product}", "week_start": f"gte.{min(weeks)}",
                                    "synced_at": f"lt.{synced_at}"}, timeout=REQUEST_TIMEOUT)
        if not d.ok:
            sys.exit(f"Clearing stale {product} rows failed ({d.status_code}): {d.text[:300]}")
        if orders_ok:
            d = requests.delete(f"{supabase_url}/rest/v1/sla_otd_city_orders",
                                headers={"apikey": key, "Authorization": f"Bearer {key}"},
                                params={"product": f"eq.{product}", "week_start": f"gte.{min(weeks)}",
                                        "synced_at": f"lt.{synced_at}"}, timeout=REQUEST_TIMEOUT)
            if not d.ok:
                sys.exit(f"Clearing stale {product} order rows failed ({d.status_code}): {d.text[:300]}")
        if not delay_ok:
            continue
        d = requests.delete(f"{supabase_url}/rest/v1/sla_otd_city_delay_weekly",
                            headers={"apikey": key, "Authorization": f"Bearer {key}"},
                            params={"product": f"eq.{product}", "week_start": f"gte.{min(weeks)}",
                                    "synced_at": f"lt.{synced_at}"}, timeout=REQUEST_TIMEOUT)
        if not d.ok:
            sys.exit(f"Clearing stale {product} city-delay rows failed ({d.status_code}): {d.text[:300]}")
    print("Synced.")


if __name__ == "__main__":
    main()
