import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

const src = readFileSync(new URL("../../app/javascript/controllers/activity_link_controller.js", import.meta.url), "utf8")
  .replace(/^import .*$/m, "class Controller {}")
const { default: ActivityLink } = await import("data:text/javascript," + encodeURIComponent(src))

async function open(event, answer = async () => ({ ok: true })) {
  const log = []
  globalThis.document = { querySelector: () => ({ content: "token" }) }
  globalThis.window = { Turbo: { visit: (href) => log.push(`visit ${href}`) } }
  globalThis.fetch = async (url, options) => {
    log.push(`${options.method} ${url} ${options.headers["X-CSRF-Token"]}`)
    const response = await answer(options)
    log.push("answered")
    return response
  }
  const link = Object.assign(new ActivityLink(), { element: { href: "/topics/1#message-2" }, urlValue: "/activities/3/read" })
  await link.open({ type: "click", button: 0, preventDefault: () => log.push("prevented"), ...event })
  return log
}

const MARK = "POST /activities/3/read token"

test("a click follows the link after the entry is marked", async () => {
  assert.deepEqual(await open({}), ["prevented", MARK, "answered", "visit /topics/1#message-2"])
})

test("a click for a new tab marks the entry and leaves the link to the browser", async () => {
  for (const event of [{ ctrlKey: true }, { metaKey: true }, { shiftKey: true }, { type: "auxclick", button: 1 }]) {
    assert.deepEqual(await open(event), [MARK, "answered"])
  }
})

test("the right button marks nothing", async () => {
  assert.deepEqual(await open({ type: "auxclick", button: 2 }), [])
})

test("the link is followed when the request fails", async (t) => {
  t.mock.method(console, "warn", () => {})
  const log = await open({}, async () => { throw new TypeError("failed") })
  assert.deepEqual(log, ["prevented", MARK, "visit /topics/1#message-2"])
})

test("the link is followed when the request takes too long", async (t) => {
  t.mock.method(console, "warn", () => {})
  const ms = []
  t.mock.method(AbortSignal, "timeout", (limit) => { ms.push(limit); return AbortSignal.abort() })
  const log = await open({}, async ({ signal }) => signal.throwIfAborted())
  assert.deepEqual(ms, [3000])
  assert.deepEqual(log, ["prevented", MARK, "visit /topics/1#message-2"])
})
