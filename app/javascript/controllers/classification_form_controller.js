import { Controller } from "@hotwired/stimulus"

const SIZED = ["feature", "performance"]

export default class extends Controller {
  static targets = ["kind", "sized", "bug"]

  connect() {
    this.sync()
  }

  sync() {
    const checked = this.kindTargets.find((el) => el.checked)
    const kind = checked ? checked.value : null
    this.toggle(this.sizedTargets, SIZED.includes(kind))
    this.toggle(this.bugTargets, kind === "bug")
  }

  toggle(sections, show) {
    sections.forEach((section) => {
      section.hidden = !show
      section.querySelectorAll("input").forEach((input) => {
        input.disabled = !show
        if (!show && input.type !== "hidden") input.checked = false
      })
    })
  }
}
