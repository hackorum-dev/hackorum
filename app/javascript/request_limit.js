export function showLimit(response, element) {
  const message = response.headers.get("X-Hackorum-Message")
  if (!message) return false

  const area = element === document.documentElement ? document.body : element
  const error = area.querySelector(":scope > .request-limit") || document.createElement("p")
  error.className = "request-limit"
  error.setAttribute("role", "alert")
  error.textContent = message
  if (area.matches("turbo-frame")) area.querySelectorAll(".loading-indicator, .fa-spinner, .modal-loading").forEach(node => node.remove())
  area.prepend(error)
  return true
}

document.addEventListener("turbo:before-fetch-response", event => {
  const response = event.detail.fetchResponse.response
  if (event.target.matches("a") || !showLimit(response, event.target)) return
  event.preventDefault()
  if (event.target === document.documentElement) window.Turbo.session.navigator.currentVisit?.fail()
})
