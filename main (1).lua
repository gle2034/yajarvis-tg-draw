local busy = false

local function setting(key)
  return (tostring(jarvis.settings[key] or ""):gsub("%s+", ""))
end

-- Текст ошибки без токена бота
local function safe(text)
  local token = setting("bot_token")
  text = tostring(text)
  if token ~= "" then
    local from = token:gsub("%p", "%%%0")
    text = text:gsub(from, "***")
  end
  return text:sub(1, 180)
end

-- Пишет и в карточку плагина, и в журнал колонки
local function note(text)
  text = safe(text)
  jarvis.status(text)
  jarvis.log("tg-draw: " .. text)
end

local function finish(status)
  busy = false
  note(status)
end

local function telegram(method, opts, done)
  opts.method = "POST"
  opts.timeout_ms = 25000
  jarvis.fetch_async("https://api.telegram.org/bot" .. setting("bot_token") .. "/" .. method, opts, done)
end

local function fail(reason)
  finish("Ошибка: " .. reason)
  pcall(telegram, "sendMessage", {
    headers = { ["Content-Type"] = "application/json" },
    body = jarvis.json.encode({ chat_id = setting("chat_id"), text = "Не получилось нарисовать: " .. safe(reason) }),
  }, function(res)
    if not res.ok then
      note("Telegram недоступен, код " .. tostring(res.status) .. " " .. tostring(res.error or res.body or ""))
    end
  end)
end

local function send_photo(image, mime, caption)
  telegram("sendPhoto", { multipart = {
    { name = "chat_id", value = setting("chat_id") },
    { name = "caption", value = caption },
    { name = "photo", filename = mime == "image/png" and "art.png" or "art.jpg", content_type = mime, data_base64 = image },
  } }, function(res)
    if res.ok then
      finish("Картинка отправлена")
    else
      fail("Telegram вернул код " .. tostring(res.status) .. " " .. tostring(res.error or res.body or ""))
    end
  end)
end

-- Обрезка по символам, чтобы не разрезать русскую букву пополам
local function caption(text, limit)
  local cut = utf8.offset(text, limit + 1)
  return cut and text:sub(1, cut - 1) or text
end

-- Ответ Cloudflare берём в base64 (так ядро пропускает до 4 МБ) и раскодируем здесь
local pairs12
local function b64decode(data)
  if not pairs12 then
    local abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    pairs12 = {}
    for i = 0, 4095 do
      local a, b = (i >> 6) + 1, (i & 63) + 1
      pairs12[abc:sub(a, a) .. abc:sub(b, b)] = i
    end
  end
  local tail = data:match("=*$")
  data = data:gsub("=", "A")
  local out = data:gsub("(..)(..)", function(x, y)
    local n = pairs12[x] * 4096 + pairs12[y]
    return string.char(n >> 16, (n >> 8) & 255, n & 255)
  end)
  return out:sub(1, #out - #tail)
end

-- На один вызов ядро даёт 2 секунды, поэтому большой ответ раскодируем по кускам таймером
local CHUNK = 128 * 1024 -- кратно 4, чтобы не разрывать base64
local function decode_in_steps(data, done)
  local parts, pos = {}, 1
  local function step()
    local ok, piece = pcall(b64decode, data:sub(pos, pos + CHUNK - 1))
    if not ok then return done(nil, piece) end
    parts[#parts + 1] = piece
    pos = pos + CHUNK
    if pos <= #data then
      jarvis.timers.after(100, step)
    else
      data = nil
      done(table.concat(parts))
    end
  end
  step()
end

local function send_cloudflare(data, prompt)
  decode_in_steps(data, function(text, err)
    if not text then return fail("не раскодировал ответ: " .. tostring(err)) end
    local image = text:match('"image"%s*:%s*"([^"]+)"')
    if not image then
      return fail("в ответе нет картинки: " .. text:sub(1, 120))
    end
    image = image:gsub("\\/", "/")
    note("картинка получена, отправляю в Telegram")
    local sent, send_err = pcall(send_photo, image, "image/jpeg", caption(prompt, 200))
    if not sent then fail(tostring(send_err)) end
  end)
end

local function draw(prompt)
  prompt = tostring(prompt or ""):match("^%s*(.-)%s*$")
  if prompt == "" then return "Что нарисовать?" end
  if setting("bot_token") == "" or setting("chat_id") == "" then
    return "Заполните токен бота и chat_id в настройках плагина."
  end
  if busy then return "Ещё рисую прошлую картинку." end

  local key = setting("api_key")
  local url, headers
  if key ~= "" then
    url = "https://gen.pollinations.ai/image/" .. jarvis.urlencode(prompt) .. "?model=flux&width=1024&height=1024"
    headers = { Authorization = "Bearer " .. key }
  else
    url = "https://image.pollinations.ai/prompt/" .. jarvis.urlencode(prompt) .. "?width=1024&height=1024&nologo=true"
  end

  local opts = { headers = headers, timeout_ms = 25000, response_encoding = "base64" }
  local account, cf_token = setting("cf_account"), setting("cf_token")
  local cloudflare = account ~= "" and cf_token ~= ""
  if cloudflare then
    url = "https://api.cloudflare.com/client/v4/accounts/" .. account .. "/ai/run/@cf/black-forest-labs/flux-1-schnell"
    opts = {
      method = "POST", timeout_ms = 25000, response_encoding = "base64",
      headers = { Authorization = "Bearer " .. cf_token, ["Content-Type"] = "application/json" },
      body = jarvis.json.encode({ prompt = caption(prompt, 2000) }),
    }
  end

  busy = true
  local ok, err = pcall(jarvis.fetch_async, url, opts, function(res)
    if not res.ok then
      return fail("генератор вернул код " .. tostring(res.status) .. " " .. tostring(res.error or (cloudflare and res.body_base64 and b64decode(res.body_base64)) or ""))
    end
    if cloudflare then
      if not res.body_base64 then return fail("пустой ответ Cloudflare") end
      return send_cloudflare(res.body_base64, prompt)
    end
    local mime = (res.headers and res.headers["content-type"] or "image/jpeg"):match("^[^;]+")
    local image = mime:match("^image/") and res.body_base64
    if not image then return fail("генератор прислал не картинку") end
    note("картинка получена, отправляю в Telegram")
    local sent, send_err = pcall(send_photo, image, mime, caption(prompt, 200))
    if not sent then fail(tostring(send_err)) end
  end)
  if not ok then
    busy = false
    note("не удалось начать: " .. tostring(err))
    return "Не удалось начать: " .. safe(err)
  end
  if busy then note("Рисую через " .. (cloudflare and "Cloudflare" or "Pollinations")) end
  return "Рисую, пришлю в Телеграм."
end

return {
  init = function() jarvis.status("Готов рисовать") end,
  tools = { {
    name = "draw_to_telegram",
    description = "Нарисовать (сгенерировать) картинку и отправить в Telegram пользователя. Вызывай на просьбы нарисовать, сгенерировать картинку или изображение.",
    parameters = {
      type = "object",
      properties = { prompt = { type = "string", description = "Подробное описание картинки на английском языке" } },
      required = { "prompt" },
    },
    handler = function(args) return draw(type(args) == "table" and args.prompt) end,
  } },
  -- Запасная быстрая фраза без ИИ: «картинка <что нарисовать>»
  command = function(text)
    local prompt = text:match("^картинка (.+)$")
    if prompt then return draw(prompt) end
    return nil
  end,
}
