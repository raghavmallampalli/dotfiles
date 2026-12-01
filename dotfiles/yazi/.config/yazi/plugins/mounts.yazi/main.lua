-- Mount, open, unmount and eject devices through gio (gvfs), the same backend Nautilus uses.
-- Covers anything gvfs lists: USB drives, SD cards and other disks (udisks2), phones (MTP),
-- cameras (gphoto2), iPhones (afc) and network shares that are already mounted.
--
--   plugin mounts            pick a device, mount it if needed, open it
--   plugin mounts -- unmount pick a mounted device and eject it if it can be (USB drives:
--                            safe to unplug), otherwise unmount it (phones, shares)
--
-- Only depends on `gio` (glib) and a few stable yazi APIs (Command, ya.which, ya.emit).

local KEYS = "123456789abcdefhijklnopqrstvwxyz"

local get_cwd = ya.sync(function() return tostring(cx.active.current.cwd) end)

local function notify(content, level)
	ya.notify { title = "Mounts", content = content, timeout = level == "error" and 8 or 4, level = level or "info" }
end

local function gio(args)
	local out, err = Command("gio"):arg(args):stdout(Command.PIPED):stderr(Command.PIPED):output()
	if not out then
		return nil, "gio failed to run: " .. tostring(err)
	elseif not out.status.success then
		local msg = out.stderr:gsub("%s+$", "")
		return nil, msg ~= "" and msg or ("gio " .. args[1] .. " failed")
	end
	return out.stdout
end

-- Parse `gio mount -li` into a flat list of entries the user can pick from.
local function list()
	local text, err = gio { "mount", "-li" }
	if not text then
		return nil, err
	end

	local volumes, mounts = {}, {}
	local vol, obj -- current volume, and the object property lines belong to
	for line in text:gmatch("[^\n]+") do
		local indent = #line:match("^(%s*)")
		local vname = line:match("^%s*Volume%(%d+%): (.*)$")
		local mname, muri = line:match("^%s*Mount%(%d+%): (.-) %-> (%S+)$")
		if line:match("^Drive%(%d+%):") then
			vol, obj = nil, nil
		elseif vname then
			vol = { name = vname, indent = indent }
			volumes[#volumes + 1], obj = vol, vol
		elseif mname then
			local m = { name = mname, uri = muri }
			if vol and indent > vol.indent then
				vol.mount = m
			else
				vol = nil
				mounts[#mounts + 1] = m
			end
			obj = m
		elseif obj then
			local key, val = line:match("^%s+([%w_]+)=(.*)$")
			if key then
				obj[key] = val
			end
			local dev = line:match("unix%-device: '(.-)'")
			if dev then
				obj.device = dev
			end
			local monitor = line:match("Type: %S+ %(GProxyVolumeMonitor(%w+)%)")
			if monitor then
				obj.kind = monitor == "UDisks2" and "disk" or monitor
			end
		end
	end

	local entries, seen = {}, {}
	for _, v in ipairs(volumes) do
		if v.mount or v.can_mount == "1" then
			entries[#entries + 1] = {
				name = v.name,
				kind = v.kind,
				uri = v.mount and v.mount.uri,
				root = v.activation_root,
				device = v.device,
				can_eject = v.can_eject == "1" or (v.mount and v.mount.can_eject == "1"),
			}
			if v.mount then
				seen[v.mount.uri] = true
			end
		end
	end
	-- Mounts without a volume (e.g. smb/sftp shares), skipping shadow copies of volume mounts
	for _, m in ipairs(mounts) do
		if m.is_shadowed ~= "1" and not seen[m.uri] then
			seen[m.uri] = true
			entries[#entries + 1] = { name = m.name, uri = m.uri, can_eject = m.can_eject == "1" }
		end
	end
	return entries
end

local function local_path(uri)
	if uri:match("^file://") then
		return (uri:gsub("^file://", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
	end
	local info, err = gio { "info", uri }
	if not info then
		return nil, err
	end
	local path = info:match("\nlocal path: ([^\n]+)")
	return path, path or ("No local path for " .. uri .. " (is gvfs-fuse installed?)")
end

-- Short labels, since the picker cuts off long ones: "Pixel 8 · MTP · mounted"
local function pick(entries, show_state)
	if #entries == 0 then
		return nil
	end
	local cands = {}
	for i, e in ipairs(entries) do
		local parts = { e.name }
		if e.kind then
			parts[#parts + 1] = e.kind
		end
		if show_state and e.uri then
			parts[#parts + 1] = "mounted"
		end
		cands[i] = { on = KEYS:sub(i, i), desc = table.concat(parts, " · ") }
	end
	local idx = ya.which { cands = cands }
	return idx and entries[idx]
end

local function same(a, b)
	return a.name == b.name and a.root == b.root and a.device == b.device
end

local function mount(e)
	local args
	if e.root then
		args = { "mount", e.root }
	elseif e.device and e.device:match("^/dev/") and not e.device:match("^/dev/bus/") then
		args = { "mount", "-d", e.device }
	else
		return nil, "Don't know how to mount " .. e.name
	end
	local _, err = gio(args)
	if err then
		return nil, err
	end
	local entries, lerr = list()
	for _, x in ipairs(entries or {}) do
		if same(x, e) and x.uri then
			return x.uri
		end
	end
	return nil, lerr or (e.name .. " mounted, but gio doesn't list where")
end

local function open()
	local entries, err = list()
	if not entries then
		return notify(err, "error")
	elseif #entries == 0 then
		return notify("No devices found")
	end
	local e = #entries == 1 and entries[1] or pick(entries, true)
	if not e then
		return
	end
	local uri = e.uri
	if not uri then
		uri, err = mount(e)
		if not uri then
			return notify("Couldn't mount " .. e.name .. ":\n" .. err, "error")
		end
	end
	local path, perr = local_path(uri)
	if not path then
		return notify(perr, "error")
	end
	ya.emit("cd", { path, raw = true })
end

-- Eject when the device supports it (powers a USB drive down so it's safe to unplug),
-- otherwise unmount (phones, shares, internal disks)
local function release()
	local entries, err = list()
	if not entries then
		return notify(err, "error")
	end
	local mounted = {}
	for _, e in ipairs(entries) do
		if e.uri then
			mounted[#mounted + 1] = e
		end
	end
	if #mounted == 0 then
		return notify("No devices mounted")
	end
	local e = pick(mounted, false)
	if not e then
		return
	end
	local eject = e.can_eject
	-- Leave the device first, or it's busy and won't unmount
	local path = local_path(e.uri)
	local cwd = get_cwd()
	local left = path and (cwd == path or cwd:sub(1, #path + 1) == path .. "/")
	if left then
		ya.emit("cd", { os.getenv("HOME"), raw = true })
	end
	-- yazi lets go of the folder a moment after leaving it, so retry while it's busy
	local uerr
	for i = 1, left and 10 or 1 do
		_, uerr = gio { "mount", eject and "-e" or "-u", e.uri }
		if not uerr or not uerr:match("preventing") then
			break
		end
		ya.sleep(0.3)
	end
	if uerr and eject and not uerr:match("preventing") then
		eject = false
		_, uerr = gio { "mount", "-u", e.uri }
	end
	if uerr then
		return notify("Couldn't " .. (eject and "eject " or "unmount ") .. e.name .. ":\n" .. uerr, "error")
	end
	notify(e.name .. (eject and " ejected, safe to unplug" or " unmounted"))
end

return {
	entry = function(_, job)
		local action = job.args[1]
		if action == "unmount" then
			release()
		else
			open()
		end
	end,
}
