<script setup>
// Summary › IK spares: inventory level (Uniware good stock) at each of the 5 planning warehouses, one row
// per IK SKU. Separate from the main Summary table, which leaves IK out. Category comes from the store's
// effective category (Appendix override, else the sheet), so recategorising a SKU in Appendix moves it here.
// GGN and KOL are the clubbed planning warehouses (Pataudi / Panchla stock included), same as everywhere else.
// Stock is physical good stock whatever the Ongoing/Obsolete status; the colour is the DOI band
// (good / DRR) used by the main Summary table, and only appears where the SKU has demand.
import { computed } from "vue";
import { WAREHOUSES, bucketOf } from "../../composables/useSparesData.js";

const props = defineProps({
  store: { type: Object, required: true },
  title: { type: String, default: "IK spares · inventory by warehouse" },
});
const s = props.store;

const PILL = { stockout: "cell-critical", "0-7": "cell-critical", "8-15": "cell-open", "16-30": "cell-warn", "31-60": "cell-good", ">60": "" };

const rows = computed(() =>
  s.allSkus.value
    .filter((sku) => s.masterBySku.value.has(sku) && s.categoryOf(sku).toLowerCase() === "ik")
    .map((sku) => {
      const cells = WAREHOUSES.map((wh) => {
        const stocks = wh.codes.map((c) => s.stockAt(sku, c));
        const good = stocks.reduce((t, x) => t + x.good, 0);
        const bad = stocks.reduce((t, x) => t + x.bad, 0);
        const drr = s.whFigures(sku, wh).drr;
        const doi = drr > 0 ? good / drr : null;
        const tip = `Good ${fmt(good)} · Bad ${fmt(bad)} · DRR ${drr > 0 ? (+drr).toFixed(1) : "–"} · DOI ${doi == null ? "–" : Math.floor(doi)}`;
        return { wh, good, tip, cls: drr > 0 ? PILL[bucketOf(good, drr)] || "" : "" };
      });
      return { sku, vendor: s.vendorOf(sku), cells, total: cells.reduce((t, c) => t + c.good, 0) };
    })
    .sort((a, b) => a.sku.localeCompare(b.sku)));

const colTotals = computed(() => WAREHOUSES.map((wh, i) => rows.value.reduce((t, r) => t + r.cells[i].good, 0)));
const grand = computed(() => rows.value.reduce((t, r) => t + r.total, 0));
const fmt = (n) => (n == null ? "–" : Math.round(n).toLocaleString("en-IN"));
</script>

<template>
  <section class="table-card hc-view">
    <h3 class="card-caption">{{ title }}</h3>
    <p class="card-legend" style="padding:0 14px 8px; margin:0;">
      Good stock per warehouse (GGN incl. Pataudi, KOL incl. Panchla). Colour = days of inventory where the SKU has demand; hover a cell for bad stock, DRR and DOI.
    </p>
    <div v-if="!rows.length" class="card-legend">No SKUs are categorised IK.</div>
    <div v-else class="table-scroll">
      <table class="sp-table">
        <thead><tr>
          <th>SKU ID</th><th>Vendor</th>
          <th v-for="w in WAREHOUSES" :key="w.key" class="num">{{ w.label }}</th>
          <th class="num">Total</th>
        </tr></thead>
        <tbody>
          <tr v-for="r in rows" :key="r.sku">
            <td class="sku">{{ r.sku }}</td>
            <td>{{ r.vendor }}</td>
            <td v-for="c in r.cells" :key="c.wh.key" class="num hc-num" :class="c.cls" :title="c.tip">{{ fmt(c.good) }}</td>
            <td class="num hc-num"><strong>{{ fmt(r.total) }}</strong></td>
          </tr>
          <tr class="row-total">
            <td class="lab">Total · {{ rows.length }} SKUs</td><td></td>
            <td v-for="(t, i) in colTotals" :key="WAREHOUSES[i].key" class="num hc-num">{{ fmt(t) }}</td>
            <td class="num hc-num">{{ fmt(grand) }}</td>
          </tr>
        </tbody>
      </table>
    </div>
  </section>
</template>
