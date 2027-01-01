import { Controller } from "@hotwired/stimulus"

const TIMEOUT_MS = 3000

export default class extends Controller {
  static values = { url: String }

  async open(event) {
    // the right button also sends auxclick
    if (event.type === "auxclick" && event.button !== 1) return

    const newTab = event.type === "auxclick" || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey
    if (!newTab) event.preventDefault()

    const href = this.element.href
    await this.markRead()
    if (!newTab) window.Turbo.visit(href)
  }

  async markRead() {
    const token = document.querySelector("meta[name=csrf-token]")?.content
    try {
      await fetch(this.urlValue, {
        method: "POST",
        headers: { Accept: "application/json", ...(token && { "X-CSRF-Token": token }) },
        keepalive: true,
        signal: AbortSignal.timeout(TIMEOUT_MS)
      })
    } catch (e) {
      console.warn("mark read failed", e)
    }
  }
}
