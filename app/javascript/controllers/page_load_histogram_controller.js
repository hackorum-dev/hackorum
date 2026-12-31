import { Controller } from "@hotwired/stimulus"

let echarts
let echartsPromise
const loadEcharts = () => (echartsPromise ||= import("echarts").then((m) => (echarts = m)))

export default class extends Controller {
  static values = { bins: Array }

  connect() {
    this.generation = 0
    this.theme = document.documentElement.dataset.theme
    this.observer = new MutationObserver(() => {
      if (this.theme === document.documentElement.dataset.theme) return
      this.theme = document.documentElement.dataset.theme
      this.render()
    })
    this.observer.observe(document.documentElement, { attributeFilter: ["data-theme"] })
    this.sizeObserver = new ResizeObserver(() => this.chart?.resize())
    this.sizeObserver.observe(this.element)
    this.render()
  }

  disconnect() {
    this.generation++
    this.observer?.disconnect()
    this.sizeObserver?.disconnect()
    this.chart?.dispose()
    this.chart = null
  }

  async render() {
    const token = ++this.generation
    try {
      await loadEcharts()
    } catch (e) {
      if (token === this.generation && this.element.isConnected) this.fail()
      return
    }
    if (token !== this.generation || !this.element.isConnected) return

    this.chart?.dispose()
    this.element.textContent = ""
    this.chart = echarts.init(this.element, null, { renderer: "svg" })

    const style = getComputedStyle(document.documentElement)
    const textColor = style.getPropertyValue("--color-text-secondary").trim() || "#666"
    const borderColor = style.getPropertyValue("--color-border").trim() || "#ddd"
    const bins = this.binsValue || []

    this.chart.setOption({
      animation: false,
      grid: { top: 14, right: 14, bottom: 52, left: 48 },
      tooltip: {
        trigger: "axis",
        axisPointer: { type: "shadow" },
        formatter: (params) => {
          const p = Array.isArray(params) ? params[0] : params
          return `${p.name}: ${p.value} requests`
        },
      },
      xAxis: {
        type: "category",
        data: bins.map((b) => b.label),
        axisLabel: { rotate: 30, color: textColor },
        axisLine: { lineStyle: { color: borderColor } },
      },
      yAxis: {
        type: "value",
        minInterval: 1,
        axisLabel: { color: textColor },
        splitLine: { lineStyle: { color: borderColor } },
      },
      series: [
        {
          type: "bar",
          data: bins.map((b) => b.count),
          itemStyle: { color: "#4e79a7" },
          barCategoryGap: "20%",
        },
      ],
    })
  }

  fail() {
    this.chart?.dispose()
    this.chart = null
    this.element.textContent = "chart unavailable"
  }
}
