<script setup>
// SLA › Trends › On-Time Delivery › Delivery city summary: pick one delivery city and see, for each of
// RO / Locks / Spares / Refresh, how many delivered orders were on time (count and %), how many were
// delayed, and by how many days (1 / 2 / 3 / 4 / 5+ day buckets plus the average delay).
//
// Same counting rules and weeks as the facility / city table above (promised-delivery weeks for RO /
// Locks, order weeks for Spares / Refresh), so a city's on-time % here equals its % in that table.
// Delivered orders only: open orders have no delivery date to measure a delay against.
import { ref, computed, watch } from "vue";
import { useOtdCityDelayData, fetchCityOrders } from "../../composables/useOtdCityDelayData.js";
import { mondayOf, weekLabel } from "../../composables/useSlaTrendsData.js";
import { otdCls, pct, downloadCsv } from "./slaUtil.js";

const PRODUCTS = [{ id: "ro", label: "RO" }, { id: "locks", label: "Locks" }, { id: "spares", label: "Spares" }, { id: "refresh", label: "Refresh" }];
const BUCKETS = [{ k: 1, label: "1 day" }, { k: 2, label: "2 days" }, { k: 3, label: "3 days" }, { k: 4, label: "4 days" }, { k: 5, label: "5+ days" }];
const { rows, loadError, loaded, lastSynced } = useOtdCityDelayData();

// ISO week number of a Monday week_start (the same numbering the facility table's headers use).
function isoWeek(ws) {
  const d = new Date(`${ws}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + 3); // the week's Thursday decides which ISO year/week it is
  const jan1 = new Date(Date.UTC(d.getUTCFullYear(), 0, 1));
  return Math.floor((d - jan1) / 604800000) + 1;
}

const thisMonday = computed(() => mondayOf(new Date()));
const live = computed(() => rows.value.filter(r => r.week_start <= thisMonday.value));
const weeks = computed(() => [...new Set(live.value.map(r => r.week_start))].sort().slice(-5).map(w => ({
  start: w, partial: w >= thisMonday.value, label: weekLabel(w, isoWeek(w)),
})));
const cities = computed(() => {
  const n = new Map();
  for (const r of live.value) n.set(r.city, (n.get(r.city) || 0) + r.orders);
  return [...n.entries()].sort((a, b) => b[1] - a[1]).map(([c]) => c);
});

const city = ref("");
const period = ref("all"); // "all" = every week shown, or a week_start
const activeCity = computed(() => city.value || cities.value[0] || "");

const summary = computed(() => PRODUCTS.map(p => {
  const t = { id: p.id, label: p.label, delivered: 0, onTime: 0, delayed: 0, daysSum: 0, b: Object.fromEntries(BUCKETS.map(x => [x.k, 0])) };
  for (const r of live.value) {
    if (r.product !== p.id || r.city !== activeCity.value) continue;
    if (period.value !== "all" && r.week_start !== period.value) continue;
    t.delivered += r.orders;
    if (r.delay_days === 0) { t.onTime += r.orders; continue; }
    t.delayed += r.orders;
    t.daysSum += r.orders * r.delay_days;
    t.b[Math.min(r.delay_days, 5)] += r.orders;
  }
  t.onTimePct = t.delivered ? (t.onTime / t.delivered) * 100 : null;
  t.delayedPct = t.delivered ? (t.delayed / t.delivered) * 100 : null;
  t.avgDelay = t.delayed ? t.daysSum / t.delayed : null;
  return t;
}));
const n = v => (v ? v.toLocaleString("en-IN") : "–");

// Click a category row to list its orders (loaded on demand from sla_otd_city_orders).
const openProd = ref(null);
const orders = ref([]);
const ordersLoading = ref(false);
const ordersError = ref("");
const statusFilter = ref("delayed"); // delayed | ontime | all
let reqId = 0;
async function loadOrders() {
  if (!openProd.value || !activeCity.value) return;
  const id = ++reqId;
  ordersLoading.value = true; ordersError.value = "";
  const { data, error } = await fetchCityOrders(openProd.value, activeCity.value, period.value, weeks.value.map(w => w.start));
  if (id !== reqId) return; // a newer click superseded this one
  ordersLoading.value = false;
  if (error) { ordersError.value = error.message; orders.value = []; return; }
  orders.value = data;
}
function pick(id) { openProd.value = openProd.value === id ? null : id; }
watch([openProd, activeCity, period], loadOrders);
const openLabel = computed(() => PRODUCTS.find(p => p.id === openProd.value)?.label || "");
const shownOrders = computed(() => orders.value
  .filter(o => statusFilter.value === "all" || (statusFilter.value === "delayed" ? o.delay_days > 0 : o.delay_days === 0))
  .sort((a, b) => b.delay_days - a.delay_days || (a.order_id < b.order_id ? -1 : 1)));
const dash = v => (v == null || v === "" ? "–" : v);
function exportOrdersCsv() {
  downloadCsv(`otd_${openProd.value}_${activeCity.value.toLowerCase().replace(/\s+/g, "_")}_orders.csv`,
    ["Order ID", "City", "LSP", "Docket", "SKU", "Facility", "Created", "Promised", "Delivered", "Days late"],
    shownOrders.value.map(o => [o.order_id, o.city, o.lsp, o.docket_no, o.sku, o.facility, o.created_on, o.promised_on, o.delivered_on, o.delay_days]));
}

const periodLabel = computed(() => (period.value === "all"
  ? "last 4 weeks + current"
  : weeks.value.find(w => w.start === period.value)?.label.long || period.value));
const syncedLabel = computed(() => (lastSynced.value ? new Date(lastSynced.value).toLocaleString("en-IN", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }) : ""));

function exportCsv() {
  downloadCsv(`otd_city_summary_${activeCity.value.toLowerCase().replace(/\s+/g, "_")}.csv`,
    ["Category", "Delivered", "On time", "On time %", "Delayed", "Delayed %", ...BUCKETS.map(b => `Delayed ${b.label}`), "Avg days late"],
    summary.value.map(t => [t.label, t.delivered, t.onTime, t.onTimePct == null ? "" : t.onTimePct.toFixed(1), t.delayed,
      t.delayedPct == null ? "" : t.delayedPct.toFixed(1), ...BUCKETS.map(b => t.b[b.k]), t.avgDelay == null ? "" : t.avgDelay.toFixed(1)]));
}
</script>

<template>
  <section class="table-card otd-city-summary">
    <div class="sla-card-head" style="padding:14px 16px 0;">
      <div>
        <div class="sla-card-step">03c · Delivery city summary</div>
        <h3>{{ activeCity || "Pick a city" }} · {{ periodLabel }}</h3>
        <p class="desc">Delivered orders by category: how many were on time, how many were delayed, and by how many days. Weeks are promised-delivery weeks for RO / Locks and order weeks for Spares / Refresh.</p>
      </div>
      <div class="tbl-tools">
        <div class="field" style="min-width:180px;">
          <label for="otd-city-select">Delivery city</label>
          <select id="otd-city-select" :value="activeCity" @change="city = $event.target.value">
            <option v-for="c in cities" :key="c" :value="c">{{ c }}</option>
          </select>
        </div>
        <div class="field" style="min-width:200px;">
          <label for="otd-city-period">Period</label>
          <select id="otd-city-period" v-model="period">
            <option value="all">Last 4 weeks + current</option>
            <option v-for="w in weeks" :key="w.start" :value="w.start">{{ w.label.long }}{{ w.partial ? " · in progress" : "" }}</option>
          </select>
        </div>
        <button class="btn" @click="exportCsv" :disabled="!cities.length">Download CSV</button>
      </div>
    </div>

    <div v-if="loadError" class="form-error" style="margin:12px 16px;">Couldn't load the city summary: {{ loadError }}</div>
    <div v-else-if="!loaded" class="loading" style="padding:16px;">Loading…</div>
    <div v-else-if="!cities.length" class="empty-state">No city summary yet. It appears after the next weekly sync.</div>
    <div v-else class="table-scroll" style="margin-top:12px;">
      <table class="nowrap-table">
        <thead>
          <tr>
            <th rowspan="2">Category</th>
            <th rowspan="2" class="num">Delivered</th>
            <th rowspan="2" class="num">On time</th>
            <th rowspan="2" class="num">On time %</th>
            <th rowspan="2" class="num">Delayed</th>
            <th rowspan="2" class="num">Delayed %</th>
            <th :colspan="BUCKETS.length" class="num" style="text-align:center;">Delayed by</th>
            <th rowspan="2" class="num" title="Average days late across delayed orders">Avg days late</th>
          </tr>
          <tr>
            <th v-for="b in BUCKETS" :key="b.k" class="num">{{ b.label }}</th>
          </tr>
        </thead>
        <tbody>
          <tr v-for="t in summary" :key="t.id" class="clickable-row" :class="{ 'row-open': openProd === t.id }" style="cursor:pointer;" title="Click to see the order IDs" @click="pick(t.id)">
            <td><strong>{{ openProd === t.id ? "▾" : "▸" }} {{ t.label }}</strong></td>
            <td class="num mono">{{ n(t.delivered) }}</td>
            <td class="num mono">{{ n(t.onTime) }}</td>
            <td class="num mono" :class="otdCls(t.onTimePct)">{{ pct(t.onTimePct, 1) }}</td>
            <td class="num mono">{{ n(t.delayed) }}</td>
            <td class="num mono">{{ pct(t.delayedPct, 1) }}</td>
            <td v-for="b in BUCKETS" :key="b.k" class="num mono">{{ n(t.b[b.k]) }}</td>
            <td class="num mono">{{ t.avgDelay == null ? "–" : t.avgDelay.toFixed(1) }}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <div v-if="openProd" class="otd-city-orders" style="border-top:1px solid var(--border, #2a2a35); margin-top:8px;">
      <div class="sla-card-head" style="padding:14px 16px 0;">
        <div><h3>{{ openLabel }} orders · {{ activeCity }}</h3><p class="desc">Delivered orders, most days late first. {{ periodLabel }}.</p></div>
        <div class="tbl-tools">
          <select v-model="statusFilter">
            <option value="delayed">Delayed only</option>
            <option value="ontime">On time only</option>
            <option value="all">All delivered</option>
          </select>
          <span class="count">{{ shownOrders.length.toLocaleString("en-IN") }} orders</span>
          <button class="btn" @click="exportOrdersCsv" :disabled="!shownOrders.length">Download CSV</button>
        </div>
      </div>
      <div v-if="ordersError" class="form-error" style="margin:12px 16px;">Couldn't load the orders: {{ ordersError }}</div>
      <div v-else-if="ordersLoading" class="loading" style="padding:16px;">Loading orders…</div>
      <div v-else-if="!shownOrders.length" class="empty-state">No orders to show. If this is the first run, the order list appears after the next sync.</div>
      <div v-else class="table-scroll scroll-y" style="margin-top:12px; max-height:480px;">
        <table class="nowrap-table">
          <thead><tr><th>Order ID</th><th>City</th><th>LSP</th><th>Docket</th><th>SKU</th><th>Facility</th><th>Created</th><th>Promised</th><th>Delivered</th><th class="num">Days late</th></tr></thead>
          <tbody>
            <tr v-for="o in shownOrders" :key="o.id">
              <td class="mono">{{ o.order_id }}</td><td>{{ o.city }}</td><td class="mono">{{ dash(o.lsp) }}</td><td class="mono">{{ dash(o.docket_no) }}</td>
              <td>{{ dash(o.sku) }}</td><td class="mono">{{ dash(o.facility) }}</td>
              <td class="mono">{{ dash(o.created_on) }}</td><td class="mono">{{ dash(o.promised_on) }}</td><td class="mono">{{ dash(o.delivered_on) }}</td>
              <td class="num mono" :class="{ 'cell-critical': o.delay_days > 0 }">{{ o.delay_days || "–" }}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    <p class="mini-note" style="padding:8px 16px 12px; margin:0;">
      Click a category to see its order IDs. Delivered orders only (open orders have no delivery date yet). Days late = delivered date minus promised date. Colour bands: under 70% red, 90% and above green. Synced {{ syncedLabel }}.
    </p>
  </section>
</template>
