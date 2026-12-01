--- @sync entry
-- Cycle the pane split (parent, current, preview): 1:4:3 -> 1:6:1 -> 1:1:6 -> 1:4:3.
-- Any other split (e.g. after mouse-dragging) jumps to 1:1:6.
local CYCLE = { { 1, 4, 3 }, { 1, 6, 1 }, { 1, 1, 6 } }
local FALLBACK = { 1, 1, 6 }

local function is(r, t) return r[1] == t[1] and r[2] == t[2] and r[3] == t[3] end

return {
	entry = function()
		local next = FALLBACK
		for i, t in ipairs(CYCLE) do
			if is(rt.mgr.ratio, t) then
				next = CYCLE[i % #CYCLE + 1]
				break
			end
		end
		rt.mgr.ratio = next
		ui.render()
	end,
}
