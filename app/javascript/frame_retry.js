const MAX_ATTEMPTS = 3

function scheduleRetry(frame) {
  const attempts = parseInt(frame.dataset.retries || "0", 10)
  if (attempts >= MAX_ATTEMPTS) return false
  frame.dataset.retries = attempts + 1
  const delay = 1000 * 2 ** attempts + Math.random() * 500
  setTimeout(() => {
    if (frame.isConnected) frame.reload()
  }, delay)
  return true
}

function isFrameSrc(frame, url) {
  const src = frame.getAttribute("src")
  if (!src || !url) return false
  try {
    return new URL(url).href === new URL(src, location.href).href
  } catch (e) {
    return false
  }
}

document.addEventListener("turbo:frame-missing", (event) => {
  const frame = event.target
  const { response } = event.detail
  if (response.headers.get("X-Hackorum-Limit")) return event.preventDefault()
  if (response.status !== 503 || !isFrameSrc(frame, response.url)) return
  if (scheduleRetry(frame)) event.preventDefault()
})

document.addEventListener("turbo:fetch-request-error", (event) => {
  const frame = event.target
  if (frame instanceof Element && frame.localName === "turbo-frame") scheduleRetry(frame)
})

document.addEventListener("turbo:frame-load", (event) => {
  delete event.target.dataset.retries
})
