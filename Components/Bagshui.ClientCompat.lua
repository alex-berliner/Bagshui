-- Bagshui Core: Client (game version) compatibility
-- Exposes: BsCompat (and Bagshui.components.ClientCompat)
--
-- Bagshui was written against the Vanilla 1.12 API. Several WoW API functions
-- changed their return signatures in later clients (TBC 2.x / WotLK 3.x). This
-- layer normalizes the differences so the rest of the addon can keep treating
-- everything as if it were 1.12.
--
-- The two big ones:
-- - GetItemInfo() gained an `itemLevel` return as value #4 in 2.0, shifting
--   minLevel/type/subType/maxStack/equipLoc/texture down by one.
-- - GetQuestLogTitle() gained a `suggestedGroup` return as value #4 in 2.0,
--   shifting isHeader/isCollapsed/isComplete down by one.
--
-- Detection is done once via GetBuildInfo()'s tocversion (4th return), which is
-- nil on 1.12 (added in 2.0). Anything >= 20000 uses the newer signatures.

Bagshui:LoadComponent(function()


-- tocVersion: interface number for the running client (e.g. 11200, 30300).
-- Nil on 1.12 because GetBuildInfo() only returned 3 values there.
local _, _, _, tocVersion = _G.GetBuildInfo()
tocVersion = tonumber(tocVersion) or 11200


local BsCompat = {
	-- Interface version of the running client.
	tocVersion = tocVersion,

	-- True on TBC and later, where GetItemInfo()/GetQuestLogTitle() added an
	-- extra return value at position 4.
	postVanillaReturns = tocVersion >= 20000,

	-- True on TBC and later, where widget script handlers (OnClick, OnEnter, ...)
	-- receive the frame as their first parameter (`self`) instead of via the global
	-- `this`. Blizzard FrameXML handlers like ContainerFrameItemButton_OnClick read
	-- that `self` arg, so when Bagshui calls them directly it must pass the frame
	-- (proxy) as the first argument on these clients.
	widgetHandlersTakeSelf = tocVersion >= 20000,

	-- Cooldown spirals are their own "Cooldown" frame type (with a :SetCooldown
	-- method) on TBC+; on 1.12 they were "Model" frames. CreateFrame() needs the
	-- right type or :SetCooldown()/CooldownFrame_SetTimer() blow up.
	cooldownFrameType = (tocVersion >= 20000) and "Cooldown" or "Model",

	-- TBC+ made CastSpell()/CastSpellByName() protected: insecure addon code
	-- can no longer cast directly, so spell-cast buttons (Disenchant, Pick Lock)
	-- must be SecureActionButtonTemplate frames that cast via secure attributes.
	-- On 1.12 there are no secure templates and direct CastSpell() works, so this
	-- is nil and callers fall back to the old behavior.
	---@type string?
	secureActionButtonTemplate = (tocVersion >= 20000) and "SecureActionButtonTemplate" or nil,
}



-- Polyfill global strings that existed in 1.12 but were removed/renamed in later
-- clients. Bagshui formats durations with these via string.format() at load time
-- (Config\Settings.lua) and at runtime (Util.lua); if they're nil, string.format()
-- errors and aborts the entire settings table, which nils out BsSettings and
-- cascades into a broken load. Only fill in values that are actually missing so
-- localized strings are preserved on clients that still have them.
for globalName, fallback in pairs({
	INT_SPELL_DURATION_SEC = "%d Sec",
	INT_SPELL_DURATION_MIN = "%d Min",
	INT_SPELL_DURATION_HOURS = "%d Hour",
	INT_SPELL_DURATION_HOURS_P1 = "%d Hours",
	INT_SPELL_DURATION_DAYS = "%d Days",
}) do
	if _G[globalName] == nil then
		_G[globalName] = fallback
	end
end


-- Polyfill missing entries in ITEM_QUALITY_COLORS. 3.3.5a added quality 7
-- (Heirloom) -- ITEM_QUALITY7_DESC exists, but ITEM_QUALITY_COLORS[7] does not
-- (Heirloom's color is only available via the GetItemQualityColor() function).
-- Bagshui indexes ITEM_QUALITY_COLORS[quality] in several places (.r/.g/.b at load
-- in Config\Settings.lua, .hex at runtime in ItemInfo/Ui.ItemButton), so any gap
-- throws. Fill any missing 0-7 entry from GetItemQualityColor(), which returns
-- r, g, b, and a "|cffxxxxxx" hex prefix for every valid quality.
if type(_G.ITEM_QUALITY_COLORS) == "table" and type(_G.GetItemQualityColor) == "function" then
	for quality = 0, 7 do
		if _G.ITEM_QUALITY_COLORS[quality] == nil then
			local r, g, b, hex = _G.GetItemQualityColor(quality)
			if r then
				_G.ITEM_QUALITY_COLORS[quality] = { r = r, g = g, b = b, hex = hex }
			end
		end
	end
end


-- Debug error capture (OFF by default).
-- When enabled, ALL Lua errors -- including ones that surface inside Blizzard
-- FrameXML but are triggered by Bagshui -- are written to BagshuiData.__runtimeErrors
-- (with the call stack of the first one in BagshuiData.__stack), and component-load
-- failures to BagshuiData.__loadErrors, so they can all be read off disk after a
-- /reload for offline diagnosis.
-- To turn it on: enable the !BagshuiDebug addon (sets BAGSHUI_DEBUG_ON), or set
-- BsCompat.captureErrors = true.
BsCompat.captureErrors = _G.BAGSHUI_DEBUG_ON or false

-- This wraps (does not replace) the existing error handler, so popups and other
-- error addons keep working. Deduped against the last entry, and capped.
local previousErrorHandler = _G.geterrorhandler()
_G.seterrorhandler(function(errorMessage)
	if BsCompat.captureErrors and type(_G.BagshuiData) == "table" then
		local message = tostring(errorMessage)
		_G.BagshuiData.__runtimeErrors = _G.BagshuiData.__runtimeErrors or {}
		local errors = _G.BagshuiData.__runtimeErrors
		local count = table.getn(errors)
		-- Skip consecutive duplicates (OnUpdate handlers can spam the same error).
		if count < 100 and errors[count] ~= message then
			table.insert(errors, message)
		end
		-- Stack of the first captured error (helps trace errors raised inside FrameXML).
		if not _G.BagshuiData.__stack and type(_G.debugstack) == "function" then
			_G.BagshuiData.__stack = message .. "\n" .. _G.debugstack()
		end
	end
	-- Always pass through to the original handler.
	if type(previousErrorHandler) == "function" then
		return previousErrorHandler(errorMessage)
	end
end)



--- Vanilla-shaped GetItemInfo().
--- Always returns, in 1.12 order:
--- `name, link, quality, minLevel, type, subType, maxStackCount, equipLocation, texture`
--- On TBC+, the inserted `itemLevel` (return #4) is dropped so callers don't need to care.
---@param itemIdentifier string|number Item ID, name, link, or item string.
function BsCompat.GetItemInfo(itemIdentifier)
	if BsCompat.postVanillaReturns then
		local name, link, quality, _itemLevel, minLevel, itemType, subType, maxStackCount, equipLocation, texture =
			_G.GetItemInfo(itemIdentifier)
		return name, link, quality, minLevel, itemType, subType, maxStackCount, equipLocation, texture
	end
	return _G.GetItemInfo(itemIdentifier)
end



--- Vanilla-shaped GetQuestLogTitle().
--- Always returns, in 1.12 order:
--- `title, level, questTag, isHeader, isCollapsed, isComplete`
--- On TBC+, the inserted `suggestedGroup` (return #4) is dropped.
---@param questIndex number Quest log index.
function BsCompat.GetQuestLogTitle(questIndex)
	if BsCompat.postVanillaReturns then
		local title, level, questTag, _suggestedGroup, isHeader, isCollapsed, isComplete =
			_G.GetQuestLogTitle(questIndex)
		return title, level, questTag, isHeader, isCollapsed, isComplete
	end
	return _G.GetQuestLogTitle(questIndex)
end



--- Safe ContainerIDToInventoryID().
--- WotLK's ContainerIDToInventoryID() raises "invalid container ID" for containers
--- that have no equippable inventory slot (backpack 0, bank -1, keyring -2). 1.12
--- tolerated those. Returns nil for them so callers can skip per-slot lock/link
--- lookups instead of erroring. Only valid bag-slot containers (>= 1) are passed
--- through to the real API.
--- NOTE: This is NOT suitable for computing the bag-button inventory ID offset
--- (which needs a real number for container 0); use `ContainerIDToInventoryID(1) - 1`
--- for that.
---@param containerId number
---@return number?
function BsCompat.ContainerIDToInventoryID(containerId)
	if type(containerId) == "number" and containerId >= 1 then
		return _G.ContainerIDToInventoryID(containerId)
	end
	return nil
end



Bagshui.environment.BsCompat = BsCompat
Bagshui.components.ClientCompat = BsCompat


end)
