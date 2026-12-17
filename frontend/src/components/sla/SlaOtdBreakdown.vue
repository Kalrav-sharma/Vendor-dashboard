<script setup>
// SLA › Trends › On-Time Delivery › by dispatch facility and delivery city, last 4 complete weeks
// plus the week in progress, for the product selected in the On-Time Delivery toggle.
//
// On-time % = on_time / delivered, the portal's existing definition, so the rows add up to the
// overall figure in the chart above. Each cell shows the % with its delivered-order count.
// "Open" columns cover orders not delivered yet in the newest week: planned (promise not reached
// or no promise assigned yet) and overdue (promise already passed).
// Weeks are PROMISED-delivery weeks for RO / Locks and ORDER weeks for Spares / Refresh, matching
// the overall metric for each (and RO / Locks open orders without a promised date are bucketed
// by order week).
import { ref, computed, watch } from "vue";
import { useOtdBreakdownData } from "../../composables/useOtdBreakdownData.js";
import { mondayOf, weekLabel } from "../../composables/useSlaTrendsData.js";
import { facilityType, FACILITY_TYPES } from "../../composables/facilityTypes.js";
import { otdCls, pct, downloadCsv } from "./slaUtil.js";

// The category switch lives in this card's own header, so the table can be flipped between RO / Locks /
// Spares / Refresh without touching the chart above. It starts on, and follows, the chart's toggle.
const props = defineProps({ product: { type: String, default: "ro" } });
const PRODUCTS = [{ id: "ro", label: "RO" }, { id: "locks", label: "Locks" }, { id: "spares", label: "Spares" }, { id: "refresh", label: "Refresh" }];
const prod = ref(props.product);
watch(() => props.product, v => { prod.value = v; });
const productLabel = computed(() => PRODUCTS.find(x => x.id === prod.value).label);
const { rows, loadError, loaded, lastSynced } = useOtdBreakdownData();

const WEEKS_SHOWN = 5; // 4 complete + the week in progress
const LOW_N = 10;      // below this many delivered orders a % is shown muted: too thin to read
const dim = ref("facility");
const metric = ref("pct"); // "pct" = on-time %, "orders" = delivered-order counts
const search = ref("");
const ftype = ref("all"); // facility view only: all | warehouse | darkstore | mfc | other

const weekBasis = computed(() => (prod.value === "ro" || prod.value === "locks" ? "promised-delivery weeks" : "order weeks"));
const thisMonday = computed(() => mondayOf(new Date()));

const mine = computed(() => rows.value.filter(r => r.product === prod.value && r.week_start <= thisMonday.value));
const weeks = computed(() => {
  const ws = [...new Set(mine.value.map(r => r.week_start))].sort().slice(-WEEKS_SHOWN);
  return ws.map(ws0 => ({
    start: ws0,
    partial: ws0 >= thisMonday.value,
    label: weekLabel(ws0, mine.value.find(r => r.week_start === ws0)?.week_no ?? ""),
  }));
});
const latest = computed(() => weeks.value.at(-1)?.start);

const FACILITY_NAMES = { UNASSIGNED: "Facility not mapped" };
const keyLabel = k => (dim.value === "facility" ? FACILITY_NAMES[k] || k : k);

const table = computed(() => {
  const byKey = new Map();
  for (const r of mine.value) {
    if (r.dim !== dim.value) continue;
    if (!byKey.has(r.dim_key)) byKey.set(r.dim_key, { key: r.dim_key, type: r.dim === "facility" ? facilityType(r.dim_key) : null, byWeek: {}, total: 0 });
    const e = byKey.get(r.dim_key);
    e.byWeek[r.week_start] = r;
    if (weeks.value.some(w => w.start === r.week_start)) e.total += r.delivered + r.open_not_due + r.open_overdue + r.open_no_promise;
  }
  const q = search.value.trim().toLowerCase();
  return [...byKey.values()]
    .filter(e => e.total > 0 && (!q || keyLabel(e.key).toLowerCase().includes(q)) && (dim.value !== "facility" || ftype.value === "all" || e.type === ftype.value))
    .sort((a, b) => b.total - a.total || a.key.localeCompare(b.key));
});

const cell = (e, w) => {
  const r = e.byWeek[w.start];
  if (!r || !r.delivered) return { text: "–", cls: "", tip: "" };
  const p = (r.on_time / r.delivered) * 100;
  const tip = `${r.on_time} of ${r.delivered} delivered on time (${pct(p, 1)})`;
  if (metric.value === "orders") return { text: r.delivered.toLocaleString("en-IN"), cls: "", tip };
  return { text: pct(p, 0), cls: r.delivered < LOW_N ? "muted" : otdCls(p), tip };
};
const openOf = e => {
  const r = e.byWeek[latest.value] || {};
  return { planned: (r.open_not_due || 0) + (r.open_no_promise || 0), overdue: r.open_overdue || 0 };
};

// Sums the same counts over any set of rows, so the total and every group subtotal tie to the overall chart above.
function summarise(entries) {
  const byWeek = {};
  for (const w of weeks.value) {
    let d = 0, o = 0;
    for (const e of entries) { const r = e.byWeek[w.start]; if (r) { d += r.delivered; o += r.on_time; } }
    byWeek[w.start] = { d, p: d ? (o / d) * 100 : null };
  }
  return {
    byWeek,
    planned: entries.reduce((s, e) => s + openOf(e).planned, 0),
    overdue: entries.reduce((s, e) => s + openOf(e).overdue, 0),
  };
}
const totals = computed(() => summarise(table.value));
// Facility view: one section per facility type (with a subtotal row); city view: one unlabelled section.
const groups = computed(() => {
  if (dim.value !== "facility") return [{ id: "all", label: null, entries: table.value }];
  return FACILITY_TYPES
    .map(g => ({ ...g, entries: table.value.filter(e => e.type === g.id) }))
    .filter(g => g.entries.length)
    .map(g => ({ ...g, sum: summarise(g.entries) }));
});
const typeCounts = computed(() => Object.fromEntries(FACILITY_TYPES.map(g => [g.id, table.value.filter(e => e.type === g.id).length])));

const syncedLabel = computed(() => (lastSynced.value ? new Date(lastSynced.value).toLocaleString("en-IN", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }) : ""));
const dimTitle = computed(() => (dim.value === "facility" ? "Dispatch facility" : "Delivery city"));

function exportCsv() {
  const head = [dimTitle.value, ...(dim.value === "facility" ? ["Type"] : []), ...weeks.value.flatMap(w => [`${w.label.short} on-time %`, `${w.label.short} delivered`]), "Planned (open, latest wk)", "Overdue (open, latest wk)"];
  downloadCsv(`otd_${prod.value}_by_${dim.value}.csv`, head, table.value.map(e => {
    const o = openOf(e);
    return [keyLabel(e.key), ...(dim.value === "facility" ? [FACILITY_TYPES.find(g => g.id === e.type).label] : []), ...weeks.value.flatMap(w => {
      const r = e.byWeek[w.start];
      return [r && r.delivered ? ((r.on_time / r.delivered) * 100).toFixed(1) : "", r ? r.delivered : ""];
    }), o.planned, o.overdue];
  }));
}
</script>

<template>
  <section class="table-card otd-breakdown">
    <div class="sla-card-head" style="padding:14px 16px 0;">
      <div>
        <div class="sla-card-step">03b · On-time delivery by {{ dim === 'facility' ? 'dispatch facility' : 'delivery city' }}</div>
        <h3>{{ productLabel }} orders · last 4 weeks + current</h3>
        <p class="desc">{{ metric === 'pct' ? 'On-time % of delivered orders' : 'Orders delivered' }}. Weeks are {{ weekBasis }}. Hover a cell for the on-time count. Planned and Overdue are open orders in the latest week.</p>
      </div>
      <div class="tbl-tools">
        <div class="seg sm" title="Order category">
          <button v-for="o in PRODUCTS" :key="o.id" :class="{ active: prod === o.id }" @click="prod = o.id">{{ o.label }}</button>
        </div>
        <div class="seg sm">
          <button :class="{ active: dim === 'facility' }" @click="dim = 'facility'">Facility</button>
          <button :class="{ active: dim === 'city' }" @click="dim = 'city'">City</button>
        </div>
        <div v-if="dim === 'facility'" class="seg sm" title="Filter by facility type">
          <button :class="{ active: ftype === 'all' }" @click="ftype = 'all'">All</button>
          <button v-for="g in FACILITY_TYPES" :key="g.id" :class="{ active: ftype === g.id }" @click="ftype = g.id">{{ g.label }}</button>
        </div>
        <div class="seg sm" title="What the week columns show">
          <button :class="{ active: metric === 'pct' }" @click="metric = 'pct'">On-time %</button>
          <button :class="{ active: metric === 'orders' }" @click="metric = 'orders'">Orders</button>
        </div>
        <span class="count">{{ table.length }} {{ dim === 'facility' ? 'facilities' : 'cities' }}</span>
        <button class="btn" @click="exportCsv" :disabled="!table.length">Download CSV</button>
      </div>
    </div>
    <div class="field" style="max-width: 340px; margin: 12px 16px 0;">
      <label for="otd-breakdown-search">Search {{ dim === 'facility' ? 'dispatch facility' : 'delivery city' }}…</label>
      <input id="otd-breakdown-search" v-model="search" type="text" placeholder="Type to search…">
    </div>

    <div v-if="loadError" class="form-error" style="margin:12px 16px;">Couldn't load the breakdown: {{ loadError }}</div>
    <div v-else-if="!loaded" class="loading" style="padding:16px;">Loading…</div>
    <div v-else-if="!weeks.length" class="empty-state">No {{ productLabel }} breakdown yet. It appears after the next weekly sync.</div>
    <div v-else class="table-scroll scroll-y" style="margin-top:12px; max-height:560px;">
      <table class="nowrap-table">
        <thead>
          <tr>
            <th>{{ dimTitle }}</th>
            <th v-for="w in weeks" :key="w.start" class="num" :title="w.label.long">{{ w.label.short }}<span v-if="w.partial"> · in progress</span></th>
            <th class="num" title="Not delivered yet, promise date not reached (or no promise assigned yet)">Planned</th>
            <th class="num" title="Not delivered, promise date already passed">Overdue</th>
          </tr>
        </thead>
        <tbody>
          <tr class="total-row">
            <td><strong>{{ dim === 'facility' && ftype !== 'all' ? 'Selected facilities' : (dim === 'facility' ? 'All facilities' : 'All cities') }}</strong></td>
            <td v-for="w in weeks" :key="w.start" class="num mono" :class="metric === 'pct' && totals.byWeek[w.start].d ? otdCls(totals.byWeek[w.start].p) : ''">
              <strong>{{ metric === 'pct' ? pct(totals.byWeek[w.start].p, 1) : totals.byWeek[w.start].d.toLocaleString("en-IN") }}</strong>
            </td>
            <td class="num mono">{{ totals.planned.toLocaleString("en-IN") }}</td>
            <td class="num mono">{{ totals.overdue.toLocaleString("en-IN") }}</td>
          </tr>
          <template v-for="g in groups" :key="g.id">
            <tr v-if="g.label" class="group-row">
              <td><strong>{{ g.label }}</strong> <small class="mono">{{ g.entries.length }}</small></td>
              <td v-for="w in weeks" :key="w.start" class="num mono" :class="metric === 'pct' && g.sum.byWeek[w.start].d ? otdCls(g.sum.byWeek[w.start].p) : ''">
                <strong>{{ metric === 'pct' ? pct(g.sum.byWeek[w.start].p, 1) : g.sum.byWeek[w.start].d.toLocaleString("en-IN") }}</strong>
              </td>
              <td class="num mono">{{ g.sum.planned || "–" }}</td>
              <td class="num mono">{{ g.sum.overdue || "–" }}</td>
            </tr>
            <tr v-for="e in g.entries" :key="e.key">
              <td :style="g.label ? 'padding-left:24px' : ''">{{ keyLabel(e.key) }}</td>
              <td v-for="w in weeks" :key="w.start" class="num mono" :class="cell(e, w).cls" :title="cell(e, w).tip" :style="cell(e, w).cls === 'muted' ? 'opacity:.55' : ''">{{ cell(e, w).text }}</td>
              <td class="num mono">{{ openOf(e).planned || "–" }}</td>
              <td class="num mono" :class="{ 'cell-critical': openOf(e).overdue }">{{ openOf(e).overdue || "–" }}</td>
            </tr>
          </template>
        </tbody>
      </table>
    </div>
    <p class="mini-note" style="padding:8px 16px 12px; margin:0;">
      <template v-if="metric === 'pct'">Colour bands: under 70% red, 90% and above green. Greyed % = fewer than {{ LOW_N }} delivered orders.</template>
      <template v-if="dim === 'facility'">Facility types follow the portal's own lists: the 5 primary warehouses (incl. Pataudi and Panchla), the tracked darkstores, and the SFX MFCs. </template>
      <template v-if="prod === 'ro' || prod === 'locks'">Planned includes orders with no promised date yet, counted in their order week. "Facility not mapped" holds orders with no dispatch facility recorded yet.</template>
      Synced {{ syncedLabel }}.
    </p>
  </section>
</template>
