import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["dialog", "frame"]
  static values = { src: String, autoOpen: Boolean }

  connect() {
    // a cached snapshot with an open dialog comes back stuck and non-modal
    this.beforeCache = () => this.close()
    document.addEventListener("turbo:before-cache", this.beforeCache)
    if (this.autoOpenValue && !this.dialogTarget.open) {
      this.open()
      this.dropTriageParam()
    }
  }

  disconnect() {
    document.removeEventListener("turbo:before-cache", this.beforeCache)
  }

  dropTriageParam() {
    const url = new URL(location.href)
    if (!url.searchParams.has("triage")) return
    url.searchParams.delete("triage")
    history.replaceState(history.state, "", url.pathname + url.search + url.hash)
  }

  open(event) {
    event?.preventDefault()
    if (this.hasFrameTarget) this.load(this.srcValue)
    this.dialogTarget.showModal()
  }

  openSrc(event) {
    const src = event.detail?.src
    if (!src) return
    this.load(src)
    if (!this.dialogTarget.open) this.dialogTarget.showModal()
  }

  load(src) {
    if (new URL(src, location.href).href !== this.frameTarget.src) this.frameTarget.setAttribute("src", src)
  }

  close() {
    this.dialogTarget.close()
  }

  backdrop(event) {
    if (event.target === this.dialogTarget) this.close()
  }

  jump(event) {
    if (event.target.closest("a[href*='#message-'], a[href='#agentic-reviews']")) this.close()
  }
}
