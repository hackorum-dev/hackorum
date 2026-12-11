const MOVE_DISTANCE = 150
const MOVE_EVENTS = 10
const MOVE_SPAN_MS = 300

export function createDetector(onHuman) {
  let done = false
  let move = null

  const fire = (via) => {
    if (done) return
    done = true
    onHuman(via)
  }

  const trackMove = (e) => {
    if (e.pointerType !== "mouse") return
    if (!move) {
      move = { first: e.timeStamp, x: e.clientX, y: e.clientY, count: 1, distance: 0 }
      return
    }
    move.distance += Math.hypot(e.clientX - move.x, e.clientY - move.y)
    move.x = e.clientX
    move.y = e.clientY
    move.count += 1
    if (move.distance >= MOVE_DISTANCE && move.count >= MOVE_EVENTS && e.timeStamp - move.first >= MOVE_SPAN_MS) {
      fire("move")
    }
  }

  return {
    feed(e) {
      if (done || !e.isTrusted) return
      if (e.type === "click") fire("click")
      else if (e.type === "keydown") fire("key")
      else if (e.type === "pointermove") trackMove(e)
    },
    markMember() {
      fire("member")
    }
  }
}

export function createIdentifier(getUmami, schedule, { tries = 20, delay = 500 } = {}) {
  return (via) => {
    let left = tries
    const attempt = () => {
      const umami = getUmami()
      if (umami && typeof umami.identify === "function") {
        umami.identify({ human: "yes", human_via: via })
      } else if (left > 0) {
        left -= 1
        schedule(attempt, delay)
      }
    }
    attempt()
  }
}

const EVENTS = ["click", "keydown", "pointermove"]

export function install() {
  if (!document.querySelector("script[data-website-id]")) return

  const identify = createIdentifier(() => window.umami, (fn, ms) => setTimeout(fn, ms))
  const listen = (e) => detector.feed(e)
  const opts = { capture: true, passive: true }
  const detector = createDetector((via) => {
    EVENTS.forEach((type) => document.removeEventListener(type, listen, opts))
    identify(via)
  })
  EVENTS.forEach((type) => document.addEventListener(type, listen, opts))

  const checkMember = () => {
    if (document.body?.dataset.auth === "member") detector.markMember()
  }
  checkMember()
  document.addEventListener("turbo:load", checkMember)
}

if (typeof window !== "undefined" && typeof document !== "undefined") install()
