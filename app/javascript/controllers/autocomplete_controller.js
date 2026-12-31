import { showLimit } from "request_limit"
import { Controller } from "@hotwired/stimulus"

let seq = 0

export default class extends Controller {
  static targets = ["input", "value", "list"]
  static values = { url: String, min: { type: Number, default: 1 } }

  initialize() {
    this.onInput = this.onInput.bind(this)
    this.onKeydown = this.onKeydown.bind(this)
    this.onBlur = this.onBlur.bind(this)
    this.onFocus = this.onFocus.bind(this)
    this.onMousedown = (event) => event.preventDefault()
    this.onClick = this.onClick.bind(this)
    this.items = []
    this.active = -1
  }

  disconnect() {
    this.cancel()
    clearTimeout(this.blurTimeout)
  }

  inputTargetConnected(input) {
    input.setAttribute("role", "combobox")
    input.setAttribute("aria-autocomplete", "list")
    input.setAttribute("aria-expanded", "false")
    input.setAttribute("autocomplete", "off")
    if (this.hasListTarget) input.setAttribute("aria-controls", this.listTarget.id)
    input.addEventListener("input", this.onInput)
    input.addEventListener("keydown", this.onKeydown)
    input.addEventListener("blur", this.onBlur)
    input.addEventListener("focus", this.onFocus)
  }

  inputTargetDisconnected(input) {
    input.removeEventListener("input", this.onInput)
    input.removeEventListener("keydown", this.onKeydown)
    input.removeEventListener("blur", this.onBlur)
    input.removeEventListener("focus", this.onFocus)
  }

  listTargetConnected(list) {
    if (!list.id) list.id = `autocomplete-list-${++seq}`
    list.setAttribute("role", "listbox")
    list.hidden = true
    if (this.hasInputTarget) this.inputTarget.setAttribute("aria-controls", list.id)
    list.addEventListener("mousedown", this.onMousedown)
    list.addEventListener("click", this.onClick)
  }

  listTargetDisconnected(list) {
    list.removeEventListener("mousedown", this.onMousedown)
    list.removeEventListener("click", this.onClick)
  }

  onInput() {
    if (this.hasValueTarget) this.valueTarget.value = ""
    this.active = -1
    this.inputTarget.removeAttribute("aria-activedescendant")
    this.cancel()
    const q = this.inputTarget.value.trim()
    if (q.length < this.minValue) {
      this.items = []
      return this.close()
    }

    this.timeout = setTimeout(() => this.load(q), 200)
  }

  onFocus() {
    if (this.minValue === 0 && this.inputTarget.value.trim() === "") this.load("")
  }

  onKeydown(event) {
    const open = this.isOpen()
    switch (event.key) {
      case "ArrowDown":
      case "ArrowUp":
        if (!this.items.length) return
        event.preventDefault()
        if (!open) this.open()
        this.move(event.key === "ArrowDown" ? 1 : -1)
        break
      case "Enter":
        if (open && this.active >= 0) {
          event.preventDefault()
          this.pick(this.active)
        } else {
          this.close()
        }
        break
      case "Escape":
        if (!open) return
        event.preventDefault()
        event.stopPropagation()
        this.cancel()
        this.close()
        break
      case "Tab":
        this.close()
        break
    }
  }

  onBlur() {
    clearTimeout(this.blurTimeout)
    this.blurTimeout = setTimeout(() => this.close(), 150)
  }

  onClick(event) {
    const option = event.target.closest("[role=option]")
    if (!option || !this.listTarget.contains(option)) return

    this.pick(Number(option.dataset.index))
  }

  async load(q) {
    const url = new URL(this.urlValue, window.location.href)
    url.searchParams.set("q", q)
    const controller = new AbortController()
    this.abort = controller
    try {
      const response = await fetch(url, {
        headers: { Accept: "application/json" },
        credentials: "same-origin",
        signal: controller.signal
      })
      if (showLimit(response, this.element)) return this.close()
      if (!response.ok) return this.close()
      const items = await response.json()
      if (this.abort !== controller || document.activeElement !== this.inputTarget) return
      this.render(Array.isArray(items) ? items : [])
    } catch (error) {
      if (error.name !== "AbortError") this.close()
    }
  }

  cancel() {
    clearTimeout(this.timeout)
    this.abort?.abort()
    this.abort = null
  }

  render(items) {
    this.items = items
    this.active = -1
    const options = items.map((item, index) => {
      const li = document.createElement("li")
      li.id = `${this.listTarget.id}-${index}`
      li.className = "autocomplete-option"
      li.setAttribute("role", "option")
      li.setAttribute("aria-selected", "false")
      li.dataset.index = index
      li.textContent = this.optionText(item)
      return li
    })
    this.listTarget.replaceChildren(...options)
    items.length ? this.open() : this.close()
  }

  optionText(item) {
    if (item.title === undefined) return item.label ?? item.name ?? ""
    const verdict = item.verdict ? ` - ${String(item.verdict).replaceAll("_", " ")}` : ""
    return `#${item.id} ${item.title}${verdict}`
  }

  label(item) {
    if (item.id == null) return ""
    return item.title ?? item.name ?? ""
  }

  move(step) {
    const count = this.items.length
    this.active = this.active < 0 ? (step > 0 ? 0 : count - 1) : (this.active + step + count) % count
    this.listTarget.querySelectorAll("[role=option]").forEach((el, index) => {
      const on = index === this.active
      el.setAttribute("aria-selected", on ? "true" : "false")
      el.classList.toggle("is-active", on)
      if (on) el.scrollIntoView({ block: "nearest" })
    })
    this.inputTarget.setAttribute("aria-activedescendant", `${this.listTarget.id}-${this.active}`)
  }

  pick(index) {
    const item = this.items[index]
    if (!item) return

    if (this.hasValueTarget) this.valueTarget.value = item.id ?? ""
    this.inputTarget.value = this.label(item)
    this.cancel()
    this.close()
    this.dispatch("picked", { detail: { id: item.id, label: this.label(item), item } })
  }

  isOpen() {
    return this.hasListTarget && !this.listTarget.hidden
  }

  open() {
    this.listTarget.hidden = false
    this.inputTarget.setAttribute("aria-expanded", "true")
  }

  close() {
    clearTimeout(this.blurTimeout)
    this.active = -1
    if (this.hasInputTarget) {
      this.inputTarget.setAttribute("aria-expanded", "false")
      this.inputTarget.removeAttribute("aria-activedescendant")
    }
    if (this.hasListTarget) this.listTarget.hidden = true
  }
}
