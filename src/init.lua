local Driver = require("st.driver")
local capabilities = require("st.capabilities")
local log = require("log")
local cosock = require("cosock")
local http = cosock.asyncify("socket.http")
local ltn12 = require("ltn12")
local json = require("dkjson")

-- LIFX API URL
local LIFX_API_URL = "https://api.lifx.com/v1/scenes"

local function get_api_token(device)
  -- The creator device has the API token in preferences
  if device.preferences and device.preferences.apiToken and device.preferences.apiToken ~= "" then
    return device.preferences.apiToken
  end

  -- If it's a child device, try to get the parent's token
  local parent_device_id = device.parent_device_id
  if parent_device_id then
    for _, d in pairs(device.driver:get_devices()) do
      if d.id == parent_device_id then
        if d.preferences and d.preferences.apiToken and d.preferences.apiToken ~= "" then
          return d.preferences.apiToken
        end
      end
    end
  end

  log.error("LIFX API Token not found in preferences.")
  return nil
end

local function make_lifx_request(url, method, token, body_payload)
  local response_body = {}
  local headers = {
    ["Authorization"] = "Bearer " .. token,
    ["Content-Type"] = "application/json"
  }

  local request_params = {
    url = url,
    method = method,
    headers = headers,
    sink = ltn12.sink.table(response_body),
  }

  if body_payload then
    local payload = json.encode(body_payload)
    headers["Content-Length"] = tostring(#payload)
    request_params.source = ltn12.source.string(payload)
  end

  log.info("Making request to LIFX: " .. method .. " " .. url)

  local success, response_code, response_headers, response_status = http.request(request_params)

  local response_string = table.concat(response_body)

  -- If success is 1, it means the request itself succeeded and we check response_code
  if success == 1 then
    log.info("LIFX Response Code: " .. tostring(response_code))
  else
    log.info("LIFX Request failed to connect. Success val: " .. tostring(success))
    response_code = success -- in failure case, success string may hold the error message
  end

  if response_code and response_code >= 200 and response_code < 300 then
    if response_string and #response_string > 0 then
      local data, pos, err = json.decode(response_string, 1, nil)
      if err then
        log.error("Error decoding JSON response: " .. tostring(err))
        return nil
      end
      return data
    end
    return true
  else
    log.error("LIFX API Request failed. Code: " .. tostring(response_code) .. ", Response: " .. tostring(response_string))
    return nil
  end
end

local function discover_scenes(driver, device)
  local token = get_api_token(device)
  if not token then
    log.error("Cannot sync scenes without API token.")
    return
  end

  log.info("Syncing scenes from LIFX Cloud...")
  local scenes = make_lifx_request(LIFX_API_URL, "GET", token, nil)

  if scenes and type(scenes) == "table" then
    for _, scene in ipairs(scenes) do
      log.info("Found scene: " .. scene.name .. " (UUID: " .. scene.uuid .. ")")

      -- Create child device
      local create_device_msg = {
        type = "LAN",
        device_network_id = "lifx-scene-" .. scene.uuid,
        label = scene.name .. " Scene",
        profile = "lifx-scene-button",
        manufacturer = "LIFX",
        model = "Scene",
        vendor_provided_label = scene.name,
        parent_device_id = device.id
      }

      -- Actually, st.driver try_create_device takes different args in Lua
      driver:try_create_device(create_device_msg)

      -- The driver will handle the newly created device in device_added lifecycle event.
    end
  else
    log.error("Failed to retrieve scenes or no scenes found.")
  end
end

local function handle_refresh(driver, device, command)
  if device.profile.id == "lifx-scene-creator" then
    -- When the creator device is refreshed, it syncs the scenes.
    device.thread:queue_event(discover_scenes, driver, device)
  end
end

local function handle_push(driver, device, command)
  log.info("Scene button pushed for " .. device.label)

  local token = get_api_token(device)
  if not token then
    log.error("Cannot activate scene without API token.")
    return
  end

  -- The network ID is in the format "lifx-scene-UUID"
  local uuid = device.device_network_id:match("lifx%-scene%-(.+)")
  if not uuid then
    log.error("Could not determine scene UUID from device_network_id: " .. device.device_network_id)
    return
  end

  local transition = 1.0
  if device.preferences and device.preferences.defaultTransition then
    transition = device.preferences.defaultTransition
  end

  local url = LIFX_API_URL .. "/scene_id:" .. uuid .. "/activate"
  local payload = {
    duration = transition
  }

  -- Send momentary on event immediately
  device:emit_event(capabilities.switch.switch.on())
  device:emit_event(capabilities.momentary.pushed())

  -- Execute the request asynchronously so we don't block
  device.thread:queue_event(function()
    make_lifx_request(url, "PUT", token, payload)

    -- Turn switch off after 1 second to create momentary effect that automations can detect
    device.thread:call_with_delay(1, function()
      device:emit_event(capabilities.switch.switch.off())
    end)
  end)
end

local function handle_switch_on(driver, device, command)
  -- Delegate to push handler
  handle_push(driver, device, command)
end

local function handle_switch_off(driver, device, command)
  -- Do nothing, momentary resets automatically
  log.info("Switch off command ignored for momentary switch " .. device.label)
end

-- Lifecycle Handlers
local function device_init(driver, device)
  log.info("Device initialized: " .. device.id .. " (" .. device.label .. ")")
  if device.profile.id == "lifx-scene-button" then
    device:emit_event(capabilities.switch.switch.off())
  end
end

local function device_added(driver, device)
  log.info("Device added: " .. device.id)
end

local function discovery_handler(driver, _, should_continue)
  -- Create the creator device if it doesn't exist
  -- We can't automatically know if it exists from this handler easily without tracking state,
  -- but typical pattern for cloud-connected virtual devices without actual LAN discovery is
  -- to let the user add the "Creator" device manually or create it on first discovery run.

  log.info("Starting Discovery...")

  -- Check if creator device exists
  local has_creator = false
  for _, device in pairs(driver:get_devices()) do
    if device.profile.id == "lifx-scene-creator" then
      has_creator = true
      break
    end
  end

  if not has_creator then
    log.info("Creating LIFX Scene Creator device.")
    local create_device_msg = {
      type = "LAN",
      device_network_id = "lifx-scene-creator-main",
      label = "LIFX Scene Manager",
      profile = "lifx-scene-creator",
      manufacturer = "LIFX",
      model = "Scene Manager",
      vendor_provided_label = "LIFX Scene Manager"
    }
    driver:try_create_device(create_device_msg)
  else
    log.info("LIFX Scene Creator device already exists.")
  end
end

local lifx_driver = Driver("lifx-scene-switch", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added
  },
  capability_handlers = {
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = handle_push,
    },
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_switch_on,
      [capabilities.switch.commands.off.NAME] = handle_switch_off,
    }
  }
})

log.info("LIFX Scene Switch Edge Driver Started")
lifx_driver:run()
