-- luajit list_mark_test.lua <rendered list_mark.lua>
local cb
local text
io.open = function(path) assert(path == '/etc/rspamd/list-mark.key'); return { read = function() return ('k'):rep(64) end, close = function() end } end
package.preload['rspamd_cryptobox_hash'] = function()
  return { create_specific_keyed = function(key, kind)
    assert(key == ('k'):rep(64) and kind == 'sha256')
    return { update = function(_, t) text = t end, hex = function() return 'MAC' end }
  end }
end
rspamd_config = { register_symbol = function(_, o) assert(o.name == 'LIST_MARK' and o.type == 'postfilter'); cb = o.callback end }
dofile(arg[1])

local receiver, sender = 'receiver@ci.hackorum.test', 'pgsql-hackers-owner+M12-3456@lists.postgresql.org'
local function run(o)
  local mark, action
  text = nil
  local symbols = o.symbols or { R_SPF_ALLOW = {}, R_DKIM_ALLOW = { 'Example.com:s=a', 'example.com:s=b', 'other.org:s=c' } }
  cb({
    get_recipients = function(_, t) assert(t[1] == 'smtp' and t[2] == 'orig'); return o.rcpt or { { addr = receiver } } end,
    get_from = function(_, t) assert(t[1] == 'smtp' and t[2] == 'orig'); return { { addr = o.from or sender } } end,
    has_symbol = function(_, n) return symbols[n] ~= nil end,
    get_symbol = function(_, n) return symbols[n] and { { options = symbols[n] } } end,
    get_header = function(_, n) assert(n == 'Message-Id'); return o.id ~= false and (o.id or 'x') or nil end,
    get_message_id = function() return o.id or 'abc@example.com' end,
    set_milter_reply = function(_, r) mark = r.add_headers['X-Hackorum-List-Mark'] end,
    set_pre_result = function(_, a) action = type(a) == 'table' and a.action or a end,
  })
  return mark, action
end

local good = 'v1; from=' .. sender:lower() .. '; dkim=example.com,other.org; mac=MAC'
local bare = 'v1; from=' .. sender:lower() .. '; dkim=; mac=MAC'
local cases = {
  { 'delivery', {}, good, 'no action' },
  { 'receiver, case', { rcpt = { { addr = 'Receiver@CI.hackorum.test' } } }, good, 'no action' },
  { 'no signature', { symbols = { R_SPF_ALLOW = {} } }, bare, 'no action' },
  { 'two recipients', { rcpt = { { addr = receiver }, { addr = 'dutow@ci.hackorum.test' } } } },
  { 'other recipient', { rcpt = { { addr = 'dutow@ci.hackorum.test' } } } },
  { 'notice of the list server', { from = 'pgsql-hackers-owner@lists.postgresql.org' } },
  { 'other domain', { from = 'pgsql-hackers-owner+M12-3456@example.com' } },
  { 'domain as a part', { from = 'pgsql-hackers-owner+M12-3456@lists.postgresql.org.example.com' } },
  { 'text around it', { from = 'x@pgsql-hackers-owner+M12-3456@lists.postgresql.org' } },
  { 'bounce', { from = '' } },
  { 'spf fails', { symbols = { R_SPF_FAIL = {} } } },
  { 'spf lookup fails', { symbols = { R_SPF_DNSFAIL = {} } }, nil, 'soft reject' },
  { 'spf lookup fails, other mail', { from = 'a@example.com', symbols = { R_SPF_DNSFAIL = {} } } },
  { 'no message id', { id = false } },
  { 'empty message id', { id = '' } },
  { 'undef message id', { id = 'undef' } },
}
local bad = 0
for _, c in ipairs(cases) do
  local mark, action = run(c[2])
  if mark ~= c[3] or action ~= c[4] then bad = bad + 1; print('FAIL ' .. c[1] .. ': ' .. tostring(mark) .. ' / ' .. tostring(action)) end
end
run({})
if text ~= 'v1\n' .. sender:lower() .. '\nexample.com,other.org\nabc@example.com' then bad = bad + 1; print('FAIL signed text: ' .. tostring(text)) end
if bad > 0 then os.exit(1) end
print(#cases + 1 .. ' lua cases ok')
