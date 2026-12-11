import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

const src = readFileSync(new URL("../../app/javascript/umami_human.js", import.meta.url), "utf8")
const m = await import("data:text/javascript," + encodeURIComponent(src))

const mv = (x, y, t, extra = {}) => ({
  type: "pointermove", isTrusted: true, pointerType: "mouse", clientX: x, clientY: y, timeStamp: t, ...extra
})

function detect() {
  const calls = []
  const d = m.createDetector((via) => calls.push(via))
  return { d, calls }
}

const layout = readFileSync(new URL("../../app/views/layouts/application.html.slim", import.meta.url), "utf8")
const hookSrc = layout.match(/window\.hkUmamiBeforeSend = function[\s\S]*?\n\s*};/)[0]

function beforeSend(auth) {
  const window = {}
  const document = { body: auth === undefined ? { dataset: {} } : { dataset: { auth } } }
  new Function("window", "document", hookSrc)(window, document)
  return window.hkUmamiBeforeSend
}

test("layout hook sets tag from body data-auth", () => {
  assert.equal(beforeSend("member")("event", { url: "/" }).tag, "member")
  assert.equal(beforeSend("guest")("identify", { url: "/" }).tag, "guest")
  assert.deepEqual(beforeSend(undefined)("event", { url: "/" }), { url: "/" })
  assert.deepEqual(beforeSend("bogus")("event", { url: "/" }), { url: "/" })
  assert.equal(beforeSend("guest")("event", null), null)
})

test("trusted click marks human via click", () => {
  const { d, calls } = detect()
  d.feed({ type: "click", isTrusted: true })
  assert.deepEqual(calls, ["click"])
})

test("untrusted click ignored", () => {
  const { d, calls } = detect()
  d.feed({ type: "click", isTrusted: false })
  assert.deepEqual(calls, [])
})

test("keydown marks human via key", () => {
  const { d, calls } = detect()
  d.feed({ type: "keydown", isTrusted: true })
  assert.deepEqual(calls, ["key"])
})

test("scroll never counts", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 50; i++) d.feed({ type: "scroll", isTrusted: true, timeStamp: i * 50 })
  assert.deepEqual(calls, [])
})

test("mouse move over threshold marks move", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 12; i++) d.feed(mv(i * 20, 0, i * 50))
  assert.deepEqual(calls, ["move"])
})

test("jumpy move not enough", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 3; i++) d.feed(mv(i * 200, 0, i * 300))
  assert.deepEqual(calls, [])
})

test("fast move not enough", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 12; i++) d.feed(mv(i * 20, 0, i * 10))
  assert.deepEqual(calls, [])
})

test("untrusted move ignored", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 30; i++) d.feed(mv(i * 20, 0, i * 50, { isTrusted: false }))
  assert.deepEqual(calls, [])
})

test("touch pointermove ignored", () => {
  const { d, calls } = detect()
  for (let i = 0; i < 30; i++) d.feed(mv(i * 20, 0, i * 50, { pointerType: "touch" }))
  assert.deepEqual(calls, [])
})

test("fires once", () => {
  const { d, calls } = detect()
  d.feed({ type: "click", isTrusted: true })
  d.feed({ type: "keydown", isTrusted: true })
  d.markMember()
  assert.deepEqual(calls, ["click"])
})

test("markMember marks member", () => {
  const { d, calls } = detect()
  d.markMember()
  assert.deepEqual(calls, ["member"])
})

function fakeSchedule() {
  const queue = []
  const schedule = (fn, ms) => queue.push([fn, ms])
  const drain = () => { while (queue.length) queue.shift()[0]() }
  return { schedule, drain, queue }
}

test("identifier waits for umami", () => {
  const { schedule, drain } = fakeSchedule()
  const sent = []
  let runs = 0
  const getUmami = () => (++runs > 2 ? { identify: (data) => sent.push(data) } : undefined)
  m.createIdentifier(getUmami, schedule)("move")
  drain()
  assert.deepEqual(sent, [{ human: "yes", human_via: "move" }])
})

test("identifier gives up", () => {
  const { schedule, drain } = fakeSchedule()
  let scheduled = 0
  const counting = (fn, ms) => { scheduled++; schedule(fn, ms) }
  assert.doesNotThrow(() => {
    m.createIdentifier(() => undefined, counting, { tries: 3 })("click")
    drain()
  })
  assert.equal(scheduled, 3)
})
