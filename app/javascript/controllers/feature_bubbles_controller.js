import { Controller } from "@hotwired/stimulus"

let echarts
let d3
let libsPromise
const loadLibs = () => (libsPromise ||= Promise.all([import("echarts"), import("d3-hierarchy")])
  .then(([e, d]) => { echarts = e; d3 = d }))

const THREAD_CAP = 30
const KIND_LABELS = {
  category: "Category", area: "Area", group: "Feature", direct: "Placed directly",
  thread: "Thread", none: "No area yet", more: "Other threads",
}

// One tree, three views. Series share an id so ECharts morphs between them.
export default class extends Controller {
  static targets = ["chart", "empty", "metric", "view"]
  static values = { data: Object }

  connect() {
    this.view = "circles"
    this.metric = this.hasMetricTarget ? this.metricTarget.value : "messages"
    this.generation = 0
    this.theme = document.documentElement.dataset.theme
    this.themeObserver = new MutationObserver(() => {
      if (this.theme === document.documentElement.dataset.theme) return
      this.theme = document.documentElement.dataset.theme
      this.draw()
    })
    this.themeObserver.observe(document.documentElement, { attributeFilter: ["data-theme"] })
    this.sizeObserver = new ResizeObserver(() => this.resize())
    this.sizeObserver.observe(this.chartTarget)
    this.render()
  }

  disconnect() {
    this.generation++
    this.themeObserver?.disconnect()
    this.sizeObserver?.disconnect()
    this.chart?.dispose()
    this.chart = null
  }

  setView(event) {
    this.view = event.currentTarget.dataset.view
    this.viewTargets.forEach((b) => {
      const on = b === event.currentTarget
      b.classList.toggle("is-on", on)
      b.setAttribute("aria-pressed", on)
    })
    this.draw()
  }

  setMetric(event) {
    this.metric = event.target.value
    this.draw()
  }

  async render() {
    const token = ++this.generation
    try {
      await loadLibs()
    } catch (e) {
      if (token === this.generation) this.fail()
      return
    }
    if (token !== this.generation || !this.element.isConnected) return
    this.chart = echarts.init(this.chartTarget, null, { renderer: "svg" })
    this.draw()
  }

  resize() {
    if (!this.chart) return
    const { width, height } = this.chartTarget.getBoundingClientRect()
    if (!width || !height || (width === this.width && height === this.height)) return
    this.chart.resize()
    if (this.view === "circles") this.draw()
  }

  draw() {
    if (!this.chart) return
    const label = (this.dataValue.metrics.find((m) => m.key === this.metric) || {}).label || this.metric
    const p = palette(this.element)
    const root = buildTree(this.dataValue.nodes, this.metric, p)
    const empty = root.children.length === 0
    this.chartTarget.hidden = empty
    if (this.hasEmptyTarget) {
      this.emptyTarget.hidden = !empty
      this.emptyTarget.textContent = `No ${label.toLowerCase()} in this view.`
    }
    if (empty) return
    const rect = this.chartTarget.getBoundingClientRect()
    // closed dialog: nothing to lay out, the size observer redraws on open
    if (!rect.width || !rect.height) return
    this.chart.resize()
    this.width = rect.width
    this.height = rect.height
    const ctx = { p, metrics: this.dataValue.metrics, metric: this.metric, width: rect.width, height: rect.height }
    try {
      this.chart.setOption(BUILDERS[this.view](root, ctx), { replaceMerge: ["series"] })
    } catch (e) {
      console.error(e)
      this.fail()
    }
  }

  fail() {
    this.chart?.dispose()
    this.chart = null
    this.chartTarget.textContent = "chart unavailable"
    this.chartTarget.classList.add("muted")
  }
}

// value per node for the metric; zero nodes dropped; thread lists capped
function buildTree(nodes, metric, p) {
  const toNode = (n, color) => {
    let children = (n.children || []).map((c) => toNode(c, color)).filter((c) => c.value > 0)
    if (children.length > THREAD_CAP && children.every((c) => c.kind === "thread")) {
      children.sort((a, b) => b.value - a.value)
      const rest = children.slice(THREAD_CAP)
      children = children.slice(0, THREAD_CAP)
      children.push({
        id: `${n.id}-more`, name: `+${rest.length} other threads`, kind: "more", color,
        value: rest.reduce((s, c) => s + c.value, 0), metrics: null, children: [],
      })
    }
    const value = children.length ? children.reduce((s, c) => s + c.value, 0) : (n.metrics[metric] || 0)
    return { ...n, color, value, children }
  }
  let slot = 0
  const children = nodes.map((n) => toNode(n, n.kind === "none" ? p.gray : p.slots[slot++ % p.slots.length]))
    .filter((n) => n.value > 0)
  return { id: "root", name: "", children, value: children.reduce((s, c) => s + c.value, 0) }
}

function hierarchyData(list, p, depth = 1) {
  return list.map((n) => ({
    id: n.id, name: n.name, value: n.value, node: n,
    itemStyle: { color: depth === 1 ? n.color : tint(n.color, p) },
    children: n.children.length ? hierarchyData(n.children, p, depth + 1) : undefined,
  }))
}

const tint = (color, p) => echarts.color.lerp(0.45, [color, p.card])

const BUILDERS = {
  circles(root, ctx) {
    const { p, width, height } = ctx
    const h = d3.hierarchy(root).sum((d) => (d.children && d.children.length ? 0 : d.value))
      .sort((a, b) => b.value - a.value)
    // room above for the rim label of a top circle
    d3.pack().size([width, height - 16]).padding((d) => (d.depth === 0 ? 10 : 3))(h)
    h.each((d) => { d.y += 14 })
    const items = h.descendants().filter((d) => d.depth > 0)
    return base(ctx, {
      type: "custom", id: "bubbles", coordinateSystem: "none", universalTransition: { enabled: true },
      animationDurationUpdate: 700,
      data: items.map((d) => ({ id: d.data.id, name: d.data.name, value: d.value, node: d.data })),
      renderItem(params) {
        const d = items[params.dataIndex]
        const outer = d.depth === 1
        const hasKids = d.children && d.children.length
        const color = d.data.color
        const el = {
          type: "circle", morph: true,
          shape: { cx: d.x, cy: d.y, r: d.r },
          style: outer && hasKids
            ? { fill: color, opacity: 1, fillOpacity: 0.12, stroke: color, lineWidth: 1.5 }
            : { fill: outer ? color : tint(color, p), stroke: p.card, lineWidth: 0.5 },
        }
        const text = circleLabel(d, outer && hasKids)
        if (text) {
          const top = outer && hasKids
          el.textContent = {
            type: "text",
            style: top
              ? {
                  text, fill: p.text, align: "center", verticalAlign: "middle", font: "600 13px sans-serif",
                  backgroundColor: p.card, borderColor: color, borderWidth: 1.5, borderRadius: 10, padding: [2, 8],
                }
              : {
                  text, fill: p.text, align: "center", verticalAlign: "middle", font: "400 11px sans-serif",
                  textShadowColor: p.card, textShadowBlur: 3,
                },
          }
          // outer name sits on the rim, inner names in the middle
          el.textConfig = top ? { position: ["50%", 0] } : { position: "inside" }
        }
        return el
      },
    })
  },

  sunburst(root, ctx) {
    const { p, width, height } = ctx
    // label room along the ring, in px
    const ring = (share) => Math.max(0, (Math.min(width, height) / 2) * share - 12)
    return base(ctx, {
      type: "sunburst", id: "bubbles", universalTransition: { enabled: true }, animationDurationUpdate: 700,
      radius: ["12%", "95%"], nodeClick: false, sort: "desc",
      data: hierarchyData(root.children, p),
      itemStyle: { borderColor: p.card, borderWidth: 1 },
      emphasis: { focus: "ancestor" },
      levels: [
        {},
        { r0: "12%", r: "55%", label: { rotate: "radial", color: "#fff", fontWeight: 600, minAngle: 6, width: ring(0.43), overflow: "truncate" } },
        { r0: "55%", r: "95%", label: { rotate: "radial", color: p.text, fontSize: 11, minAngle: 4, width: ring(0.4), overflow: "truncate" } },
      ],
    })
  },

  treemap(root, ctx) {
    const { p } = ctx
    return base(ctx, {
      type: "treemap", id: "bubbles", universalTransition: { enabled: true }, animationDurationUpdate: 700,
      roam: false, nodeClick: false, breadcrumb: { show: false },
      top: 0, left: 0, right: 0, bottom: 0,
      data: hierarchyData(root.children, p),
      label: { color: p.text, fontSize: 11 },
      upperLabel: { show: true, height: 22, color: p.text, fontWeight: 600 },
      levels: [
        { itemStyle: { borderColor: p.card, borderWidth: 0, gapWidth: 4 } },
        { itemStyle: { borderColor: p.card, borderWidth: 3, gapWidth: 2 }, upperLabel: { show: true } },
        { itemStyle: { borderColor: p.card, borderWidth: 1 } },
      ],
    })
  },
}

function base(ctx, series) {
  const { p } = ctx
  return {
    animationDurationUpdate: 700,
    tooltip: {
      enterable: true, confine: true, triggerOn: "mousemove|click", hideDelay: 300,
      backgroundColor: p.card, borderColor: p.border, textStyle: { color: p.text },
      formatter: (params) => tooltip(params.data?.node, ctx),
    },
    series: [series],
  }
}

function circleLabel(d, top) {
  const name = d.data.name || ""
  if (top) {
    if (d.r < 40) return null
    return echarts.format.truncateText(name, Math.max(d.r * 2.2, 100), "600 13px sans-serif", "...")
  }
  if (d.r < 18) return null
  return echarts.format.truncateText(name, d.r * 1.8, "400 11px sans-serif", "...")
}

function tooltip(node, ctx) {
  if (!node) return ""
  const { metrics, metric, p } = ctx
  const head = `<div style="max-width:22rem;white-space:normal"><b>${esc(node.name)}</b>` +
    ` <span style="color:${p.muted}">${esc(KIND_LABELS[node.kind] || "")}</span></div>`
  if (!node.metrics) {
    const label = (metrics.find((m) => m.key === metric) || {}).label || metric
    return `${head}<div>${esc(label)}: <b>${fmt(node.value)}</b></div>`
  }
  const rows = metrics.map((m) => {
    const v = fmt(node.metrics[m.key])
    return m.key === metric ? `<div><b>${esc(m.label)}: ${v}</b></div>` : `<div>${esc(m.label)}: ${v}</div>`
  }).join("")
  const links = [
    node.url && `<a href="${esc(node.url)}">${node.kind === "thread" ? "Open thread" : "Open"}</a>`,
    node.page_url && `<a href="${esc(node.page_url)}">Feature page</a>`,
  ].filter(Boolean).join(" &middot; ")
  return head + rows + (links ? `<div style="margin-top:4px">${links}</div>` : "")
}

const fmt = (n) => (n ?? 0).toLocaleString()
const esc = (s) => echarts.format.encodeHTML(String(s ?? ""))

// read from the element: containers like the modal override the tokens
function palette(el) {
  const style = getComputedStyle(el)
  const v = (name) => style.getPropertyValue(name).trim()
  return {
    slots: [v("--stats-c1"), v("--stats-c2"), v("--stats-c3"), v("--stats-c4"), v("--stats-c5")],
    gray: v("--stats-gray"), card: v("--color-bg-card"), border: v("--color-border"),
    text: v("--color-text-primary"), muted: v("--color-text-muted"),
  }
}
