import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static values = { confirm: String }

  submit() {
    this.element.requestSubmit()
  }

  confirm(event) {
    if (this.hasConfirmValue && !window.confirm(this.confirmValue)) {
      event.preventDefault()
    }
  }

  disableSubmit() {
    const button = this.element.querySelector("[type=submit]")
    if (button) button.disabled = true
  }
}
