<script setup>
// Summary › one table per spares category the main Summary table leaves out (IK, Refresh): inventory level
// (Uniware good stock) at each of the 5 planning warehouses, one row per SKU of that category. Category comes
// from the store's effective category (Appendix override, else the sheet), so recategorising a SKU in
// Appendix moves it between tables. GGN and KOL are the clubbed planning warehouses (Pataudi / Panchla
// stock included), same as everywhere else. Stock is physical good stock whatever the Ongoing/Obsolete status;
// the colour is the DOI band (good / DRR) used by the main Summary table and only appears where the SKU has
// demand. With `withDoi`, each warehouse also gets a DOI column (good / DRR; the Total DOI is total good /
// total DRR). Click a count (or a row / column total) for the stock, DRR, DOI and supply status behind it:
// what is in transit, its ETA, GRN pending or a planned dispatch, same as the main Summary table's panel.
import { ref, computed } from "vue";
import { WAREHOUSES, bucketOf } from "../../composables/useSparesData.js";

const props = defineProps({
  store: { type: Object, required: true },
  category: { type: String, required: true },           // effective category, case-insensitive: "ik", "refresh"
  title: { type: String, required: true },
  withDoi: { type: Boolean, default: false },
  lastPattern: { type: String, default: "" },           // SKUs matching this regex are listed after all others
  excludePattern: { type: String, default: "" },        // SKUs matching this regex are left out of the table
  allLabel: { type: String, default: "All SKUs" },
});
const s = props.store;

const PILL = { stockout: "cell-critical", "0-7": "cell-critical", "8-15": "cell-open", "16-30": "cell-warn", "31-60": "cell-good", ">60": "" };

const lastRe = props.lastPattern ? new RegExp(props.lastPattern, "i") : null;
const isLast = (sku) => (lastRe ? lastRe.test(sku) : false);
const excludeRe = props.excludePattern ? new RegExp(props.excludePattern, "i") : null;

const fmt = (n) => (n == null ? "–" : Math.round(n).toLocaleString("en-IN"));
const fmtDrr = (n) => (n > 0 ? (+n).toFixed(1) : "–");
const doiOf = (good, drr) => (drr > 0 ? Math.floor(good / drr) : null);

const rows = computed(() =>
  s.allSkus.value
    .filter((sku) => s.masterBySku.value.has(sku) && s.categoryOf(sku).toLowerCase() === props.category.toLowerCase() && !(excludeRe && excludeRe.test(sku)))
    .map((sku) => {
      const cells = WAREHOUSES.map((wh) => {
        const stocks = wh.codes.map((c) => s.stockAt(sku, c));
        const good = stocks.reduce((t, x) => t + x.good, 0);
        const bad = stocks.reduce((t, x) => t + x.bad, 0);
        const fig = s.whFigures(sku, wh);
        const drr = fig.drr;
        const doi = doiOf(good, drr);
        const tip = `Good ${fmt(good)} · Bad ${fmt(bad)} · DRR ${fmtDrr(drr)} · DOI ${doi == null ? "–" : doi}`;
        return { wh, good, drr, doi, transit: fig.inTransit, tip: fig.inTransit > 0 ? `${tip} · In transit ${fmt(fig.inTransit)}` : tip, cls: drr > 0 ? PILL[bucketOf(good, drr)] || "" : "" };
      });
      const total = cells.reduce((t, c) => t + c.good, 0);
      const totalDrr = cells.reduce((t, c) => t + c.drr, 0);
      return { sku, cells, total, totalDoi: doiOf(total, totalDrr) };
    })
    .sort((a, b) => isLast(a.sku) - isLast(b.sku) || a.sku.localeCompare(b.sku)));

const colTotals = computed(() => WAREHOUSES.map((wh, i) => {
  const good = rows.value.reduce((t, r) => t + r.cells[i].good, 0);
  const drr = rows.value.reduce((t, r) => t + r.cells[i].drr, 0);
  return { good, doi: doiOf(good, drr) };
}));
const grand = computed(() => {
  const good = rows.value.reduce((t, r) => t + r.total, 0);
  const drr = rows.value.reduce((t, r) => t + r.cells.reduce((u, c) => u + c.drr, 0), 0);
  return { good, doi: doiOf(good, drr) };
});

// Selection: { sku, w } -- sku null = every SKU in the table, w null = every warehouse.
const sel = ref(null);
const isSel = (sku, w) => sel.value && sel.value.sku === sku && sel.value.w === w;
function pick(sku, w) { sel.value = isSel(sku, w) ? null : { sku, w }; }
const detail = computed(() => {
  if (!sel.value) return null;
  const { sku, w } = sel.value;
  const skus = sku ? [sku] : rows.value.map((r) => r.sku);
  const whs = w ? WAREHOUSES.filter((x) => x.key === w) : WAREHOUSES;
  const out = [];
  for (const k of skus) {
    for (const wh of whs) {
      const stocks = wh.codes.map((c) => s.stockAt(k, c));
      const fig = s.whFigures(k, wh);
      const good = stocks.reduce((t, x) => t + x.good, 0);
      out.push({ sku: k, wh, good, bad: stocks.reduce((t, x) => t + x.bad, 0), drr: fig.drr, doi: fig.drr > 0 ? good / fig.drr : null, supply: s.supplyStatus(k, wh) });
    }
  }
  out.sort((a, b) => (a.doi ?? 1e9) - (b.doi ?? 1e9) || a.sku.localeCompare(b.sku));
  return { title: `${sku || props.allLabel} · ${w ? WAREHOUSES.find((x) => x.key === w).label : "All warehouses"}`, rows: out };
});

// Column widths: SKU + (stock [+ DOI]) per warehouse + total.
const skuW = computed(() => (props.withDoi ? 24 : 34));
const colW = computed(() => (props.withDoi ? 6.5 : 11));
</script>

<template>
  <section class="table-card hc-view">
    <h3 class="card-caption">{{ title }}</h3>
    <p class="card-legend" style="padding:0 14px 8px; margin:0;">
      Good stock{{ withDoi ? " and DOI (good stock ÷ DRR)" : "" }} per warehouse (GGN incl. Pataudi, KOL incl. Panchla). Colour = days of inventory where the SKU has demand. A dot marks stock in transit. Click a count, or a row or column total, to see what's in transit with its ETA.
    </p>
    <div v-if="!rows.length" class="card-legend">No SKUs are categorised {{ category }}.</div>
    <div v-else class="table-scroll">
      <table class="sp-table ik-table">
        <colgroup>
          <col :style="`width:${skuW}%`">
          <template v-for="w in WAREHOUSES" :key="w.key"><col :style="`width:${colW}%`"><col v-if="withDoi" :style="`width:${colW}%`"></template>
          <col :style="`width:${colW}%`"><col v-if="withDoi" :style="`width:${colW}%`">
        </colgroup>
        <thead>
          <tr v-if="withDoi">
            <th></th>
            <th v-for="w in WAREHOUSES" :key="w.key" class="c grp" colspan="2">{{ w.label }}</th>
            <th class="c grp" colspan="2">Total</th>
          </tr>
          <tr>
            <th>SKU ID</th>
            <template v-if="withDoi">
              <template v-for="w in WAREHOUSES" :key="w.key"><th class="c gl">Stock</th><th class="c">DOI</th></template>
              <th class="c gl">Stock</th><th class="c">DOI</th>
            </template>
            <template v-else>
              <th v-for="w in WAREHOUSES" :key="w.key" class="c">{{ w.label }}</th>
              <th class="c">Total</th>
            </template>
          </tr>
        </thead>
        <tbody>
          <tr v-for="(r, i) in rows" :key="r.sku" :class="{ 'grp-start': isLast(r.sku) && (i === 0 || !isLast(rows[i - 1].sku)) }">
            <td class="sku">{{ r.sku }}</td>
            <template v-for="c in r.cells" :key="c.wh.key">
              <td class="c" :class="{ gl: withDoi }">
                <button type="button" class="hc-pill click" :class="[c.cls, { sel: isSel(r.sku, c.wh.key) }]" :title="c.tip" @click="pick(r.sku, c.wh.key)">{{ fmt(c.good) }}<span v-if="c.transit > 0" class="sp-transit-dot" title="Stock in transit"></span></button>
              </td>
              <td v-if="withDoi" class="c hc-num">{{ c.doi == null ? "–" : c.doi }}</td>
            </template>
            <td class="c" :class="{ gl: withDoi }">
              <button type="button" class="hc-pill click" :class="{ sel: isSel(r.sku, null) }" @click="pick(r.sku, null)"><strong>{{ fmt(r.total) }}</strong></button>
            </td>
            <td v-if="withDoi" class="c hc-num"><strong>{{ r.totalDoi == null ? "–" : r.totalDoi }}</strong></td>
          </tr>
          <tr class="row-total">
            <td class="lab">Total · {{ rows.length }} SKUs</td>
            <template v-for="(t, i) in colTotals" :key="WAREHOUSES[i].key">
              <td class="c" :class="{ gl: withDoi }">
                <button type="button" class="hc-pill click" :class="{ sel: isSel(null, WAREHOUSES[i].key) }" @click="pick(null, WAREHOUSES[i].key)">{{ fmt(t.good) }}</button>
              </td>
              <td v-if="withDoi" class="c hc-num">{{ t.doi == null ? "–" : t.doi }}</td>
            </template>
            <td class="c" :class="{ gl: withDoi }">
              <button type="button" class="hc-pill click" :class="{ sel: isSel(null, null) }" @click="pick(null, null)">{{ fmt(grand.good) }}</button>
            </td>
            <td v-if="withDoi" class="c hc-num">{{ grand.doi == null ? "–" : grand.doi }}</td>
          </tr>
        </tbody>
      </table>
    </div>

    <div v-if="detail" class="hc-detail">
      <div class="hc-detail-head">
        <span>{{ detail.title }} ({{ detail.rows.length }})</span>
        <button @click="sel = null">Close</button>
      </div>
      <div class="table-scroll">
        <table class="sp-table">
          <thead><tr>
            <th>SKU ID</th><th>WH</th><th class="num">Good stock</th><th class="num">Bad stock</th><th class="num">DRR</th><th class="num">DOI</th><th>In transit / ETA</th>
          </tr></thead>
          <tbody>
            <tr v-for="r in detail.rows" :key="r.sku + r.wh.key">
              <td class="sku">{{ r.sku }}</td>
              <td>{{ r.wh.label }}</td>
              <td class="num hc-num">{{ fmt(r.good) }}</td>
              <td class="num hc-num">{{ fmt(r.bad) }}</td>
              <td class="num hc-num">{{ fmtDrr(r.drr) }}</td>
              <td class="num hc-num">{{ r.doi == null ? "–" : Math.floor(r.doi) }}</td>
              <td><span class="sp-tag" :class="r.supply.kind">{{ r.supply.text }}</span></td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
  </section>
</template>
