-- Key Bindings Profiler
-- Original author: zimeng
-- WotLK 3.3.5a fork/maintenance: Sinus_Iridum

local ADDON_NAME = "KeyBindingsProfiler";
local KBP_VERSION = "1.03.001";
local DB_SCHEMA = 2;
local PROFILE_SCHEMA = 2;
local EXPORT_FORMAT = "KBP_WOTLK_2";
local META_KEY = "__KBP_META";
local RESTORE_KEY = "__KBP_RESTORE_POINT";
local PROFILE_BACKUP_KEY = "__KBP_PROFILE_BACKUP"; -- legacy single backup, migrated on load
local CLEAR_BACKUPS_KEY = "__KBP_CLEAR_BACKUPS";
local PROFILE_HISTORY_KEY = "__KBP_PROFILE_HISTORY";
local MAX_CLEAR_BACKUPS = 5;
local MAX_PROFILE_HISTORY = 20;

local UI = nil;
local KBP_SelectedProfile = nil;
local KBP_ListOffset = 0;
local KBP_BindingTarget = "current"; -- current/account/character
local KBP_ProfileFilter = "";
local KBP_DBReady = false;

SLASH_KBP1 = "/kbp";

local function KBP_Print(msg, r, g, b)
    if DEFAULT_CHAT_FRAME then
        DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00KBP:|r "..tostring(msg), r or 1, g or 1, b or 1);
    else
        print("KBP: "..tostring(msg));
    end
end

local function KBP_Trim(s)
    s = tostring(s or "");
    return (string.gsub(s, "^%s*(.-)%s*$", "%1"));
end

local function KBP_CopyTable(src, seen)
    if type(src) ~= "table" then return src; end
    seen = seen or {};
    if seen[src] then return seen[src]; end
    local dst = {};
    seen[src] = dst;
    for k, v in pairs(src) do dst[KBP_CopyTable(k, seen)] = KBP_CopyTable(v, seen); end
    return dst;
end

local function KBP_DateString()
    if date then return date("%d/%m/%Y %H:%M:%S"); end
    return "unknown";
end

local function KBP_GetPlayerString()
    local name = UnitName and UnitName("player") or nil;
    local realm = GetRealmName and GetRealmName() or nil;
    if name and realm then return name.." - "..realm; end
    return name or realm or "unknown";
end

local function KBP_IsReservedName(name)
    return type(name) == "string" and string.sub(name, 1, 2) == "__";
end

local function KBP_NormalizeKey(key)
    if key == nil or key == "" or key == "_NULL" then return nil; end
    return tostring(key);
end

local function KBP_GetCurrentBindingSetSafe()
    if GetCurrentBindingSet then
        local set = GetCurrentBindingSet();
        if set == 1 or set == 2 then return set; end
    end
    return 1;
end

local function KBP_BindingSetName(set)
    if tonumber(set) == 2 then return "Character"; end
    return "Account";
end

local function KBP_TargetToBindingSet(target, profile)
    if target == "account" then return 1; end
    if target == "character" then return 2; end
    if target == "profile" and type(profile) == "table" and type(profile.__meta) == "table" then
        local set = tonumber(profile.__meta.BindingSet or 0);
        if set == 1 or set == 2 then return set; end
    end
    return KBP_GetCurrentBindingSetSafe();
end

local function KBP_GetTargetLabel()
    if KBP_BindingTarget == "account" then return "Account"; end
    if KBP_BindingTarget == "character" then return "Character"; end
    return "Current ("..KBP_BindingSetName(KBP_GetCurrentBindingSetSafe())..")";
end

local function KBP_GetEntryKeys(entry)
    local keys = {};
    local seen = {};
    if type(entry) ~= "table" then return keys; end
    if type(entry.keys) == "table" then
        for i = 1, #entry.keys do
            local key = KBP_NormalizeKey(entry.keys[i]);
            if key and not seen[key] then seen[key] = true; keys[#keys + 1] = key; end
        end
    end
    local k1 = KBP_NormalizeKey(entry.key1);
    local k2 = KBP_NormalizeKey(entry.key2);
    if k1 and not seen[k1] then seen[k1] = true; keys[#keys + 1] = k1; end
    if k2 and not seen[k2] then seen[k2] = true; keys[#keys + 1] = k2; end
    table.sort(keys);
    return keys;
end

local function KBP_ProfileToKeyMap(profile, detectConflicts)
    local map = {};
    local conflicts = {};
    if type(profile) ~= "table" then return map, conflicts; end
    for i = 1, #profile do
        local entry = profile[i];
        local action = type(entry) == "table" and (entry.command or entry.action) or nil;
        if action and action ~= "" and action ~= "_NULL" then
            action = tostring(action);
            local keys = KBP_GetEntryKeys(entry);
            for j = 1, #keys do
                local key = keys[j];
                if map[key] and map[key] ~= action and detectConflicts then
                    conflicts[#conflicts + 1] = key.." => "..map[key].." / "..action;
                end
                map[key] = action;
            end
        end
    end
    return map, conflicts;
end

local function KBP_KeyMapToProfile(keyMap, name, bindingSet, oldMeta)
    local grouped = {};
    local actions = {};
    for key, action in pairs(keyMap or {}) do
        if key and action and action ~= "" then
            if not grouped[action] then grouped[action] = {}; actions[#actions + 1] = action; end
            grouped[action][#grouped[action] + 1] = key;
        end
    end
    table.sort(actions);

    local profile = {};
    local keyCount = 0;
    for i = 1, #actions do
        local action = actions[i];
        local keys = grouped[action];
        table.sort(keys);
        keyCount = keyCount + #keys;
        profile[#profile + 1] = {
            command = action,
            keys = keys,
            key1 = keys[1],
            key2 = keys[2],
        };
    end

    local meta = type(oldMeta) == "table" and KBP_CopyTable(oldMeta) or {};
    meta.Name = name or meta.Name or "";
    meta.Date = meta.Date or KBP_DateString();
    meta.BindingSet = bindingSet or meta.BindingSet or KBP_GetCurrentBindingSetSafe();
    meta.Commands = #actions;
    meta.Keys = keyCount;
    meta.SchemaVersion = PROFILE_SCHEMA;
    meta.ForkVersion = KBP_VERSION;
    profile.__meta = meta;
    return profile;
end

local function KBP_UpgradeProfile(profile, fallbackName)
    if type(profile) ~= "table" then return nil; end
    local keyMap = KBP_ProfileToKeyMap(profile, false);
    local meta = type(profile.__meta) == "table" and profile.__meta or {};
    local name = fallbackName or meta.Name or "";
    local upgraded = KBP_KeyMapToProfile(keyMap, name, meta.BindingSet, meta);
    return upgraded;
end

local function KBP_CountKeys(profile)
    local map = KBP_ProfileToKeyMap(profile, false);
    local actions = {};
    local keys = 0;
    for _, action in pairs(map) do actions[action] = true; keys = keys + 1; end
    local commands = 0;
    for _ in pairs(actions) do commands = commands + 1; end
    return commands, keys;
end

local function KBP_EnsureDB()
    if KBP_DBReady and type(saved_keybindings) == "table" then return; end
    if type(saved_keybindings) ~= "table" then saved_keybindings = {}; end
    if type(saved_keybindings[META_KEY]) ~= "table" then saved_keybindings[META_KEY] = {}; end
    if type(saved_keybindings[CLEAR_BACKUPS_KEY]) ~= "table" then saved_keybindings[CLEAR_BACKUPS_KEY] = {}; end
    if type(saved_keybindings[PROFILE_HISTORY_KEY]) ~= "table" then saved_keybindings[PROFILE_HISTORY_KEY] = {}; end

    for name, value in pairs(saved_keybindings) do
        if type(name) == "string" and type(value) == "table" and (not KBP_IsReservedName(name) or name == RESTORE_KEY) then
            saved_keybindings[name] = KBP_UpgradeProfile(value, name == RESTORE_KEY and "Restore Point" or name);
        end
    end

    local legacyBackup = saved_keybindings[PROFILE_BACKUP_KEY];
    if type(legacyBackup) == "table" and not saved_keybindings[META_KEY].LegacyProfileBackupMigrated then
        local record = { Date = legacyBackup.__meta and legacyBackup.__meta.Date or KBP_DateString(), Reason = "migrated legacy clear backup", Profiles = {} };
        for name, value in pairs(legacyBackup) do
            if type(name) == "string" and name ~= "__meta" and type(value) == "table" then
                record.Profiles[name] = KBP_UpgradeProfile(value, name);
            end
        end
        if next(record.Profiles) then
            local list = saved_keybindings[CLEAR_BACKUPS_KEY];
            list[#list + 1] = record;
            while #list > MAX_CLEAR_BACKUPS do table.remove(list, 1); end
        end
        saved_keybindings[META_KEY].LegacyProfileBackupMigrated = true;
        saved_keybindings[PROFILE_BACKUP_KEY] = nil;
    end

    saved_keybindings[META_KEY].SchemaVersion = DB_SCHEMA;
    saved_keybindings[META_KEY].ForkVersion = KBP_VERSION;
    KBP_DBReady = true;
end

local function KBP_RecordLoaded()
    KBP_EnsureDB();
    saved_keybindings[META_KEY].LastLoaded = KBP_DateString();
end

local function KBP_GetProfileNames(includeRestore)
    KBP_EnsureDB();
    local names = {};
    for name, value in pairs(saved_keybindings) do
        if type(name) == "string" and type(value) == "table" then
            if (includeRestore and name == RESTORE_KEY) or not KBP_IsReservedName(name) then
                names[#names + 1] = name;
            end
        end
    end
    table.sort(names, function(a, b)
        local al, bl = string.lower(a), string.lower(b);
        if al == bl then return a < b; end
        return al < bl;
    end);
    return names;
end

local function KBP_ResolveProfileName(name)
    KBP_EnsureDB();
    name = KBP_Trim(name);
    if name == "" then return nil, "empty"; end
    if type(saved_keybindings[name]) == "table" and not KBP_IsReservedName(name) then return name; end
    local lower = string.lower(name);
    local found = nil;
    for existing, value in pairs(saved_keybindings) do
        if type(existing) == "string" and not KBP_IsReservedName(existing) and type(value) == "table" and string.lower(existing) == lower then
            if found and found ~= existing then return nil, "ambiguous"; end
            found = existing;
        end
    end
    return found, found and nil or "missing";
end

local function KBP_FindCaseInsensitiveCollision(name, exceptName)
    local lower = string.lower(KBP_Trim(name));
    if lower == "" then return nil; end
    for existing, value in pairs(saved_keybindings or {}) do
        if type(existing) == "string" and not KBP_IsReservedName(existing) and type(value) == "table" and existing ~= exceptName and string.lower(existing) == lower then
            return existing;
        end
    end
    return nil;
end

local function KBP_GetProfile(name)
    local resolved = KBP_ResolveProfileName(name);
    if not resolved then return nil; end
    return saved_keybindings[resolved], resolved;
end

local function KBP_NameMatchesFilter(name)
    local f = string.lower(KBP_Trim(KBP_ProfileFilter));
    if f == "" then return true; end
    return string.find(string.lower(tostring(name or "")), f, 1, true) ~= nil;
end

local function KBP_GetFilteredProfileNames(includeRestore)
    local all = KBP_GetProfileNames(includeRestore);
    local filtered = {};
    for i = 1, #all do
        if KBP_NameMatchesFilter(all[i]) then filtered[#filtered + 1] = all[i]; end
    end
    return filtered, all;
end

local function KBP_IsProfileProtected(profileName)
    local profile = KBP_GetProfile(profileName);
    return type(profile) == "table" and type(profile.__meta) == "table" and profile.__meta.Protected and true or false;
end

local function KBP_SetProfileProtected(profileName, protected)
    KBP_EnsureDB();
    local resolved, why = KBP_ResolveProfileName(profileName);
    if not resolved then
        KBP_Print(why == "ambiguous" and "Profile name is ambiguous by case: "..tostring(profileName) or "Profile not found: "..tostring(profileName), 1, 0.2, 0.2);
        return false;
    end
    local profile = saved_keybindings[resolved];
    profile.__meta = profile.__meta or {};
    profile.__meta.Protected = protected and true or nil;
    profile.__meta.ProtectedDate = protected and KBP_DateString() or nil;
    KBP_Print((protected and "Protected " or "Unlocked ").."profile: "..resolved);
    return true;
end

local function KBP_AddProfileRevision(profileName, reason, profileOverride)
    KBP_EnsureDB();
    local profile = profileOverride;
    local resolved = profileName;
    if not profile then
        profile, resolved = KBP_GetProfile(profileName);
    end
    if type(profile) ~= "table" or not resolved or KBP_IsReservedName(resolved) then return false; end
    local history = saved_keybindings[PROFILE_HISTORY_KEY];
    history[#history + 1] = {
        Name = resolved,
        Date = KBP_DateString(),
        Reason = reason or "profile revision",
        Profile = KBP_CopyTable(profile),
    };
    while #history > MAX_PROFILE_HISTORY do table.remove(history, 1); end
    return true;
end

local function KBP_RestoreLatestProfileRevision(profileName)
    KBP_EnsureDB();
    profileName = KBP_Trim(profileName);
    if profileName == "" then KBP_Print("Enter the profile name to recover.", 1, 0.2, 0.2); return false; end
    local history = saved_keybindings[PROFILE_HISTORY_KEY];
    local lower = string.lower(profileName);
    local record = nil;
    for i = #history, 1, -1 do
        if type(history[i]) == "table" and type(history[i].Name) == "string" and string.lower(history[i].Name) == lower and type(history[i].Profile) == "table" then
            record = history[i];
            break;
        end
    end
    if not record then KBP_Print("No saved revision found for: "..profileName, 1, 0.2, 0.2); return false; end

    local existingName = KBP_ResolveProfileName(record.Name);
    if existingName and KBP_IsProfileProtected(existingName) then
        KBP_Print("Cannot replace protected profile: "..existingName, 1, 0.2, 0.2); return false;
    end
    if existingName then KBP_AddProfileRevision(existingName, "before restoring older revision"); end

    local restored = KBP_UpgradeProfile(KBP_CopyTable(record.Profile), record.Name);
    restored.__meta.RestoredRevisionDate = KBP_DateString();
    restored.__meta.RestoredRevisionReason = record.Reason;
    saved_keybindings[record.Name] = restored;
    KBP_Print("Restored previous revision of '"..record.Name.."' ("..tostring(record.Reason or "revision")..").");
    return true, record.Name;
end

-- Binding capture -----------------------------------------------------------

local function KBP_AddCandidateKey(set, list, key)
    key = KBP_NormalizeKey(key);
    if key and not set[key] then set[key] = true; list[#list + 1] = key; end
end

local function KBP_CollectCandidateKeys(extraKeys)
    local set, list = {}, {};
    local bases = {};

    for c = string.byte("A"), string.byte("Z") do bases[#bases + 1] = string.char(c); end
    for i = 0, 9 do bases[#bases + 1] = tostring(i); end
    for i = 1, 24 do bases[#bases + 1] = "F"..i; end
    for i = 1, 31 do bases[#bases + 1] = "BUTTON"..i; end
    for i = 0, 9 do bases[#bases + 1] = "NUMPAD"..i; end

    local extras = {
        "MOUSEWHEELUP", "MOUSEWHEELDOWN", "ESCAPE", "TAB", "SPACE", "ENTER", "BACKSPACE",
        "INSERT", "DELETE", "HOME", "END", "PAGEUP", "PAGEDOWN", "UP", "DOWN", "LEFT", "RIGHT",
        "PRINTSCREEN", "SCROLLLOCK", "PAUSE", "CAPSLOCK", "NUMPADPLUS", "NUMPADMINUS", "NUMPADMULTIPLY",
        "NUMPADDIVIDE", "NUMPADDECIMAL", "NUMPADENTER", "`", "-", "=", "[", "]", "\\", ";", "'", ",", ".", "/",
        "GRAVE", "MINUS", "EQUALS", "LEFTBRACKET", "RIGHTBRACKET", "BACKSLASH", "SEMICOLON", "APOSTROPHE", "COMMA", "PERIOD", "SLASH",
    };
    for i = 1, #extras do bases[#bases + 1] = extras[i]; end

    local modifiers = { "", "SHIFT-", "CTRL-", "ALT-", "CTRL-SHIFT-", "ALT-SHIFT-", "CTRL-ALT-", "CTRL-ALT-SHIFT-" };
    for i = 1, #bases do
        for j = 1, #modifiers do KBP_AddCandidateKey(set, list, modifiers[j]..bases[i]); end
    end

    local bindingCount = GetNumBindings and GetNumBindings() or 0;
    for i = 1, bindingCount do
        local values = { GetBinding(i) };
        local command = values[1];
        if command and command ~= "" then
            if GetBindingKey then
                local keys = { GetBindingKey(command) };
                for j = 1, #keys do KBP_AddCandidateKey(set, list, keys[j]); end
            else
                for j = 2, #values do KBP_AddCandidateKey(set, list, values[j]); end
            end
        end
    end

    if type(extraKeys) == "table" then
        for key in pairs(extraKeys) do KBP_AddCandidateKey(set, list, key); end
    end

    table.sort(list);
    return list;
end

local function KBP_CaptureKeyMap(extraKeys)
    local map = {};
    local keys = KBP_CollectCandidateKeys(extraKeys);
    if not GetBindingAction then return map; end
    for i = 1, #keys do
        local action = GetBindingAction(keys[i]);
        if action and action ~= "" then map[keys[i]] = action; end
    end
    return map;
end

local function KBP_MapKeyCount(map)
    local n = 0;
    for _ in pairs(map or {}) do n = n + 1; end
    return n;
end

local function KBP_CopyMap(map)
    local out = {};
    for k, v in pairs(map or {}) do out[k] = v; end
    return out;
end

local function KBP_UnionKeys(a, b)
    local out = {};
    for k in pairs(a or {}) do out[k] = true; end
    for k in pairs(b or {}) do out[k] = true; end
    return out;
end

local KBP_KEY_BASE_ALIASES = {
    ["`"] = "GRAVE", ["GRAVE"] = "GRAVE",
    ["-"] = "MINUS", ["MINUS"] = "MINUS",
    ["="] = "EQUALS", ["EQUALS"] = "EQUALS",
    ["["] = "LEFTBRACKET", ["LEFTBRACKET"] = "LEFTBRACKET",
    ["]"] = "RIGHTBRACKET", ["RIGHTBRACKET"] = "RIGHTBRACKET",
    ["\\"] = "BACKSLASH", ["BACKSLASH"] = "BACKSLASH",
    [";"] = "SEMICOLON", ["SEMICOLON"] = "SEMICOLON",
    ["'"] = "APOSTROPHE", ["APOSTROPHE"] = "APOSTROPHE",
    [","] = "COMMA", ["COMMA"] = "COMMA",
    ["."] = "PERIOD", ["PERIOD"] = "PERIOD",
    ["/"] = "SLASH", ["SLASH"] = "SLASH",
    ["RETURN"] = "ENTER", ["ENTER"] = "ENTER",
};

local function KBP_CanonicalKey(key)
    key = KBP_NormalizeKey(key);
    if not key then return nil; end
    key = string.upper(key);

    local mods = { CTRL = false, ALT = false, SHIFT = false };
    local rest = key;
    while true do
        local token, tail = string.match(rest, "^([A-Z]+)%-(.+)$");
        if token and mods[token] ~= nil then
            mods[token] = true;
            rest = tail;
        else
            break;
        end
    end

    rest = KBP_KEY_BASE_ALIASES[rest] or rest;
    local prefix = "";
    if mods.CTRL then prefix = prefix.."CTRL-"; end
    if mods.ALT then prefix = prefix.."ALT-"; end
    if mods.SHIFT then prefix = prefix.."SHIFT-"; end
    return prefix..rest;
end

local function KBP_CanonicalizeMap(map)
    local out, conflicts = {}, {};
    for key, action in pairs(map or {}) do
        local canonical = KBP_CanonicalKey(key);
        if canonical and action and action ~= "" then
            if out[canonical] and out[canonical] ~= action then
                conflicts[#conflicts + 1] = canonical..": alias readback conflict "..tostring(out[canonical]).." / "..tostring(action);
            else
                out[canonical] = action;
            end
        end
    end
    return out, conflicts;
end

local function KBP_GetRegisteredActionSet()
    local registered = {};
    local count = GetNumBindings and GetNumBindings() or 0;
    for i = 1, count do
        local command = GetBinding(i);
        if command and command ~= "" then registered[tostring(command)] = true; end
    end
    return registered;
end

local function KBP_IsDirectAction(action)
    if type(action) ~= "string" then return false; end
    local upper = string.upper(action);
    return string.sub(upper, 1, 6) == "CLICK "
        or string.sub(upper, 1, 6) == "SPELL "
        or string.sub(upper, 1, 5) == "ITEM "
        or string.sub(upper, 1, 6) == "MACRO ";
end

local function KBP_ActionHasCanonicalKey(action, canonicalKey)
    if not GetBindingKey or not action or action == "" then return false; end
    local keys = { GetBindingKey(action) };
    for i = 1, #keys do
        if KBP_CanonicalKey(keys[i]) == canonicalKey then return true; end
    end
    return false;
end

local function KBP_CompareMaps(expected, actual)
    local mismatches, unverified = {}, {};
    local expectedCanonical, expectedConflicts = KBP_CanonicalizeMap(expected);
    local actualCanonical, actualConflicts = KBP_CanonicalizeMap(actual);
    local registered = KBP_GetRegisteredActionSet();

    for i = 1, #expectedConflicts do mismatches[#mismatches + 1] = expectedConflicts[i]; end
    for i = 1, #actualConflicts do mismatches[#mismatches + 1] = actualConflicts[i]; end

    local all = KBP_UnionKeys(expectedCanonical, actualCanonical);
    local keys = {};
    for key in pairs(all) do keys[#keys + 1] = key; end
    table.sort(keys);

    for i = 1, #keys do
        local key = keys[i];
        local wanted, got = expectedCanonical[key], actualCanonical[key];
        if wanted ~= got then
            if wanted and not got and KBP_ActionHasCanonicalKey(wanted, key) then
                -- Alternate API confirms the assignment even though GetBindingAction()
                -- did not expose it using the candidate spelling we queried.
            elseif wanted and not got and not registered[wanted] and not KBP_IsDirectAction(wanted) then
                -- WotLK addon-defined command strings are sometimes accepted by SetBinding()
                -- but cannot be round-tripped reliably through GetBindingAction/GetBindingKey.
                -- A successful SetBinding() with no contradictory readback is therefore
                -- informational rather than a rollback condition.
                unverified[#unverified + 1] = key..": expected "..tostring(wanted).." (custom action not observable through binding APIs)";
            else
                mismatches[#mismatches + 1] = key..": "..tostring(got or "<unbound>").." -> expected "..tostring(wanted or "<unbound>");
            end
        end
    end
    return mismatches, unverified;
end

local function KBP_PrintVerificationDetails(label, lines, limit)
    if type(lines) ~= "table" or #lines == 0 then return; end
    limit = limit or 8;
    KBP_Print(label.." ("..#lines.."): ", 1, 0.35, 0.2);
    for i = 1, math.min(#lines, limit) do KBP_Print("  "..tostring(lines[i]), 1, 0.55, 0.35); end
    if #lines > limit then KBP_Print("  ..."..(#lines - limit).." more", 1, 0.55, 0.35); end
end

local function KBP_AppendUniqueLines(dst, src)
    dst = dst or {};
    local seen = {};
    for i = 1, #dst do seen[dst[i]] = true; end
    for i = 1, #(src or {}) do
        local line = src[i];
        if line and not seen[line] then dst[#dst + 1] = line; seen[line] = true; end
    end
    return dst;
end

local function KBP_SetKeyAction(key, action)
    if not SetBinding then return false; end
    if action == nil or action == "" then return SetBinding(key) and true or false; end
    return SetBinding(key, action) and true or false;
end

local function KBP_ApplyKeyMapRaw(desired, exact)
    local before = KBP_CaptureKeyMap(desired);
    local expected = exact and KBP_CopyMap(desired) or KBP_CopyMap(before);
    if not exact then for key, action in pairs(desired) do expected[key] = action; end end

    local failures = {};
    if exact then
        local keys = {};
        for key in pairs(before) do keys[#keys + 1] = key; end
        table.sort(keys);
        for i = 1, #keys do
            if not KBP_SetKeyAction(keys[i], nil) then failures[#failures + 1] = "clear "..keys[i]; end
        end
    end

    local desiredKeys = {};
    for key in pairs(desired) do desiredKeys[#desiredKeys + 1] = key; end
    table.sort(desiredKeys);
    for i = 1, #desiredKeys do
        local key = desiredKeys[i];
        if not KBP_SetKeyAction(key, desired[key]) then failures[#failures + 1] = key.." => "..desired[key]; end
    end

    local actual = KBP_CaptureKeyMap(KBP_UnionKeys(before, desired));
    local mismatches, unverified = KBP_CompareMaps(expected, actual);
    return #failures == 0 and #mismatches == 0, before, expected, actual, failures, mismatches, unverified;
end

local function KBP_MakeSnapshotFromMap(keyMap, name, bindingSet, reason)
    local meta = {
        Name = name or "",
        Date = KBP_DateString(),
        Player = KBP_GetPlayerString(),
        BindingSet = bindingSet or KBP_GetCurrentBindingSetSafe(),
        Reason = reason,
        SchemaVersion = PROFILE_SCHEMA,
        ForkVersion = KBP_VERSION,
    };
    return KBP_KeyMapToProfile(keyMap, name, bindingSet, meta);
end

local function KBP_MakeSnapshot(name, bindingSet)
    return KBP_MakeSnapshotFromMap(KBP_CaptureKeyMap(), name, bindingSet or KBP_GetCurrentBindingSetSafe());
end

local function KBP_BeginBindingContext(targetSet)
    local ctx = {
        originalSet = KBP_GetCurrentBindingSetSafe(),
        targetSet = targetSet,
        originalMap = KBP_CaptureKeyMap(),
        switched = false,
    };
    if targetSet ~= 1 and targetSet ~= 2 then return nil, "Invalid binding set."; end
    if targetSet ~= ctx.originalSet then
        if InCombatLockdown and InCombatLockdown() then return nil, "Cannot switch binding sets during combat."; end
        if not LoadBindings then return nil, "LoadBindings API is unavailable."; end
        LoadBindings(targetSet);
        if KBP_GetCurrentBindingSetSafe() ~= targetSet then
            return nil, "Could not load "..KBP_BindingSetName(targetSet).." bindings.";
        end
        ctx.switched = true;
    end
    ctx.targetMap = KBP_CaptureKeyMap();
    return ctx;
end

local function KBP_EndBindingContext(ctx)
    if not ctx or not ctx.switched then return true; end
    if not LoadBindings then return false, "LoadBindings API is unavailable while restoring the previous set."; end
    LoadBindings(ctx.originalSet);
    if KBP_GetCurrentBindingSetSafe() ~= ctx.originalSet then return false, "Could not reload the original binding set."; end

    local loaded = KBP_CaptureKeyMap(ctx.originalMap);
    local mismatch = KBP_CompareMaps(ctx.originalMap, loaded);
    if #mismatch > 0 then
        local ok, _, _, _, failures, verify = KBP_ApplyKeyMapRaw(ctx.originalMap, true);
        if not ok then
            return false, "Could not restore unsaved bindings from the original set ("..#failures.." apply failures, "..#verify.." verification mismatches).";
        end
    end
    return true;
end

local function KBP_ValidateProfile(profile)
    local errors = {};
    if type(profile) ~= "table" then errors[#errors + 1] = "Profile data is not a table."; return nil, errors, {}; end
    local map, conflicts = KBP_ProfileToKeyMap(profile, true);
    for i = 1, #conflicts do errors[#errors + 1] = "Duplicate key conflict: "..conflicts[i]; end
    if KBP_MapKeyCount(map) == 0 then errors[#errors + 1] = "Profile contains no bound keys."; end
    if KBP_MapKeyCount(map) > 2048 then errors[#errors + 1] = "Profile contains too many keys."; end

    -- Do not reject actions merely because GetBinding() does not currently enumerate
    -- them. WotLK addons legitimately use custom binding command names, and direct
    -- SPELL/ITEM/MACRO/CLICK actions can also fall outside a simple registry scan.
    -- The transactional apply/verify/rollback path below is the authoritative test.
    return map, errors, {};
end

local function KBP_SetRestorePoint(snapshot, reason)
    KBP_EnsureDB();
    if type(snapshot) ~= "table" then return; end
    local copy = KBP_UpgradeProfile(KBP_CopyTable(snapshot), "Restore Point");
    copy.__meta.Reason = reason or "automatic restore point";
    copy.__meta.Date = KBP_DateString();
    saved_keybindings[RESTORE_KEY] = copy;
    saved_keybindings[META_KEY].LastRestorePoint = copy.__meta.Date;
    saved_keybindings[META_KEY].LastRestorePointReason = copy.__meta.Reason;
end

-- Safe export / import ------------------------------------------------------

local function KBP_PercentEncode(s)
    s = tostring(s or "");
    return (string.gsub(s, "([^%w%-%._~])", function(c) return string.format("%%%02X", string.byte(c)); end));
end

local function KBP_PercentDecode(s)
    s = tostring(s or "");
    local out = {};
    local i = 1;
    while i <= string.len(s) do
        local c = string.sub(s, i, i);
        if c == "%" then
            local hex = string.sub(s, i + 1, i + 2);
            if string.len(hex) ~= 2 or not string.match(hex, "^%x%x$") then return nil, "Malformed percent escape."; end
            out[#out + 1] = string.char(tonumber(hex, 16));
            i = i + 3;
        else
            out[#out + 1] = c;
            i = i + 1;
        end
    end
    return table.concat(out);
end

local function KBP_ExportProfile(profileName)
    KBP_EnsureDB();
    local profile, resolved = KBP_GetProfile(profileName);
    if type(profile) ~= "table" then KBP_Print("Profile not found: "..tostring(profileName), 1, 0.2, 0.2); return nil; end
    local map, errors = KBP_ValidateProfile(profile);
    if not map or #errors > 0 then KBP_Print("Cannot export invalid profile: "..table.concat(errors, "; "), 1, 0.2, 0.2); return nil; end

    local keys = {};
    for key in pairs(map) do keys[#keys + 1] = key; end
    table.sort(keys);
    local pairsOut = {};
    for i = 1, #keys do pairsOut[#pairsOut + 1] = KBP_PercentEncode(keys[i]).."="..KBP_PercentEncode(map[keys[i]]); end

    local set = profile.__meta and tonumber(profile.__meta.BindingSet) or KBP_GetCurrentBindingSetSafe();
    if set ~= 1 and set ~= 2 then set = KBP_GetCurrentBindingSetSafe(); end
    local protected = KBP_IsProfileProtected(resolved) and "1" or "0";
    return EXPORT_FORMAT.."|N="..KBP_PercentEncode(resolved).."|S="..set.."|P="..protected.."|D="..table.concat(pairsOut, ";");
end

-- Strict parser for legacy KBP_WOTLK_1 exports. It accepts only the literal
-- table/string/number/boolean/nil grammar produced by the old serializer.
local function KBP_ParseLegacyLiteral(payload)
    if type(payload) ~= "string" or string.len(payload) > 2097152 then return nil, "Legacy payload is too large."; end
    local pos, len, nodes = 1, string.len(payload), 0;

    local function skipws()
        while pos <= len and string.match(string.sub(payload, pos, pos), "%s") do pos = pos + 1; end
    end

    local parseValue;

    local function parseString()
        local quote = string.sub(payload, pos, pos);
        if quote ~= '"' and quote ~= "'" then return nil, "Expected string."; end
        pos = pos + 1;
        local out = {};
        while pos <= len do
            local c = string.sub(payload, pos, pos);
            if c == quote then pos = pos + 1; return table.concat(out); end
            if c == "\\" then
                pos = pos + 1;
                if pos > len then return nil, "Bad string escape."; end
                local e = string.sub(payload, pos, pos);
                local map = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v", ["\\"] = "\\", ['"'] = '"', ["'"] = "'" };
                if map[e] then out[#out + 1] = map[e]; pos = pos + 1;
                elseif string.match(e, "%d") then
                    local digits = e;
                    pos = pos + 1;
                    for _ = 1, 2 do
                        local d = string.sub(payload, pos, pos);
                        if string.match(d, "%d") then digits = digits..d; pos = pos + 1; else break; end
                    end
                    local num = tonumber(digits);
                    if not num or num > 255 then return nil, "Bad decimal string escape."; end
                    out[#out + 1] = string.char(num);
                elseif e == "x" then
                    local hex = string.sub(payload, pos + 1, pos + 2);
                    if not string.match(hex, "^%x%x$") then return nil, "Bad hex string escape."; end
                    out[#out + 1] = string.char(tonumber(hex, 16));
                    pos = pos + 3;
                else
                    out[#out + 1] = e;
                    pos = pos + 1;
                end
            else
                out[#out + 1] = c;
                pos = pos + 1;
            end
            if #out > 65536 then return nil, "String is too large."; end
        end
        return nil, "Unterminated string.";
    end

    local function parseIdentifier()
        local start = pos;
        while pos <= len and string.match(string.sub(payload, pos, pos), "[A-Za-z0-9_]") do pos = pos + 1; end
        return string.sub(payload, start, pos - 1);
    end

    local function parseNumber()
        local rest = string.sub(payload, pos);
        local token = string.match(rest, "^[%+%-]?%d+%.?%d*[eE]?[%+%-]?%d*") or string.match(rest, "^[%+%-]?%.%d+[eE]?[%+%-]?%d*");
        if not token or token == "" then return nil, "Bad number."; end
        local number = tonumber(token);
        if not number then return nil, "Bad number."; end
        pos = pos + string.len(token);
        return number;
    end

    local function parseTable(depth)
        if depth > 16 then return nil, "Table nesting is too deep."; end
        if string.sub(payload, pos, pos) ~= "{" then return nil, "Expected table."; end
        pos = pos + 1;
        local tbl, arrayIndex = {}, 1;
        skipws();
        while pos <= len and string.sub(payload, pos, pos) ~= "}" do
            nodes = nodes + 1;
            if nodes > 20000 then return nil, "Legacy payload has too many values."; end
            skipws();
            local key = nil;
            local save = pos;
            local c = string.sub(payload, pos, pos);
            if c == "[" then
                pos = pos + 1;
                key = parseValue(depth + 1);
                if key == nil then return nil, "Invalid bracket key."; end
                skipws();
                if string.sub(payload, pos, pos) ~= "]" then return nil, "Expected ]."; end
                pos = pos + 1; skipws();
                if string.sub(payload, pos, pos) ~= "=" then return nil, "Expected = after bracket key."; end
                pos = pos + 1;
            elseif string.match(c, "[A-Za-z_]") then
                local ident = parseIdentifier();
                skipws();
                if string.sub(payload, pos, pos) == "=" then key = ident; pos = pos + 1;
                else pos = save; end
            end

            local value, err = parseValue(depth + 1);
            if err then return nil, err; end
            if key == nil then tbl[arrayIndex] = value; arrayIndex = arrayIndex + 1; else tbl[key] = value; end
            skipws();
            local sep = string.sub(payload, pos, pos);
            if sep == "," or sep == ";" then pos = pos + 1; skipws();
            elseif sep ~= "}" then return nil, "Expected , or }."; end
        end
        if string.sub(payload, pos, pos) ~= "}" then return nil, "Unterminated table."; end
        pos = pos + 1;
        return tbl;
    end

    parseValue = function(depth)
        skipws();
        local c = string.sub(payload, pos, pos);
        if c == "{" then return parseTable(depth or 0); end
        if c == '"' or c == "'" then return parseString(); end
        if string.match(c, "[%+%-%.%d]") then return parseNumber(); end
        if string.match(c, "[A-Za-z_]") then
            local ident = parseIdentifier();
            if ident == "true" then return true; end
            if ident == "false" then return false; end
            if ident == "nil" then return nil; end
            return nil, "Unexpected identifier: "..ident;
        end
        return nil, "Unexpected token near position "..pos..".";
    end

    local result, err = parseValue(0);
    if err then return nil, err; end
    skipws();
    if pos <= len then return nil, "Trailing data after legacy profile."; end
    return result;
end

local function KBP_ImportProfileString(text, overrideName)
    KBP_EnsureDB();
    text = tostring(text or "");
    if string.len(text) > 2097152 then KBP_Print("Import text is too large.", 1, 0.2, 0.2); return nil; end

    local profile = nil;
    local sourceName = nil;
    local protected = false;
    local set = KBP_GetCurrentBindingSetSafe();

    local start2 = string.find(text, EXPORT_FORMAT.."|", 1, true);
    if start2 then
        local line = string.match(string.sub(text, start2), "^[^\r\n]+") or string.sub(text, start2);
        local fields = {};
        for part in string.gmatch(line, "([^|]+)") do
            if part ~= EXPORT_FORMAT then
                local eq = string.find(part, "=", 1, true);
                if eq then fields[string.sub(part, 1, eq - 1)] = string.sub(part, eq + 1); end
            end
        end
        if not fields.D then KBP_Print("Import failed: missing profile data.", 1, 0.2, 0.2); return nil; end
        local decodedName, nameErr = KBP_PercentDecode(fields.N or "");
        if not decodedName then KBP_Print("Import failed: "..nameErr, 1, 0.2, 0.2); return nil; end
        sourceName = decodedName;
        set = tonumber(fields.S) == 2 and 2 or 1;
        protected = fields.P == "1";
        local map = {};
        if fields.D ~= "" then
            for pairText in string.gmatch(fields.D, "([^;]+)") do
                local eq = string.find(pairText, "=", 1, true);
                if not eq then KBP_Print("Import failed: malformed key/action pair.", 1, 0.2, 0.2); return nil; end
                local key, kerr = KBP_PercentDecode(string.sub(pairText, 1, eq - 1));
                local action, aerr = KBP_PercentDecode(string.sub(pairText, eq + 1));
                if not key or not action then KBP_Print("Import failed: "..tostring(kerr or aerr), 1, 0.2, 0.2); return nil; end
                if key == "" or action == "" then KBP_Print("Import failed: empty key or action.", 1, 0.2, 0.2); return nil; end
                if map[key] and map[key] ~= action then KBP_Print("Import failed: duplicate key conflict for "..key..".", 1, 0.2, 0.2); return nil; end
                map[key] = action;
            end
        end
        profile = KBP_KeyMapToProfile(map, sourceName, set, { ExportFormat = EXPORT_FORMAT, Protected = protected and true or nil });
    else
        local start1 = string.find(text, "KBP_WOTLK_1:", 1, true);
        if start1 then
            local payload = string.sub(text, start1 + string.len("KBP_WOTLK_1:"));
            local parsed, err = KBP_ParseLegacyLiteral(payload);
            if not parsed then KBP_Print("Legacy import failed safely: "..tostring(err), 1, 0.2, 0.2); return nil; end
            profile = KBP_UpgradeProfile(parsed, type(parsed.__meta) == "table" and parsed.__meta.Name or "Imported");
            sourceName = profile.__meta.Name;
            set = tonumber(profile.__meta.BindingSet) == 2 and 2 or 1;
            protected = profile.__meta.Protected and true or false;
            profile.__meta.LegacyImport = true;
        else
            KBP_Print("No "..EXPORT_FORMAT.." or legacy KBP_WOTLK_1 export string found.", 1, 0.2, 0.2); return nil;
        end
    end

    local map, errors = KBP_ValidateProfile(profile);
    if not map or #errors > 0 then KBP_Print("Import rejected: "..table.concat(errors, "; "), 1, 0.2, 0.2); return nil; end

    local name = KBP_Trim(overrideName);
    if name == "" then name = KBP_Trim(sourceName); end
    if name == "" then name = "Imported - "..KBP_DateString(); end
    if KBP_IsReservedName(name) then KBP_Print("Profile names cannot start with __.", 1, 0.2, 0.2); return nil; end
    local collision = KBP_FindCaseInsensitiveCollision(name, nil);
    if collision then KBP_Print("Profile already exists (case-insensitive): "..collision..". Use New/copy name for a different import name.", 1, 0.2, 0.2); return nil; end

    profile = KBP_KeyMapToProfile(map, name, set, profile.__meta);
    profile.__meta.Name = name;
    profile.__meta.ImportedDate = KBP_DateString();
    profile.__meta.Player = KBP_GetPlayerString();
    profile.__meta.Protected = protected and true or nil;
    saved_keybindings[name] = profile;
    local commands, keys = KBP_CountKeys(profile);
    KBP_Print("Imported '"..name.."' ("..commands.." actions, "..keys.." keys). Portable exports do not include source character/realm metadata.");
    return name;
end

-- Profile operations -------------------------------------------------------

local function KBP_SaveProfile(profileName)
    KBP_EnsureDB();
    profileName = KBP_Trim(profileName);
    if profileName == "" then KBP_Print("Enter a profile name.", 1, 0.2, 0.2); return false; end
    if KBP_IsReservedName(profileName) then KBP_Print("Profile names cannot start with __.", 1, 0.2, 0.2); return false; end

    local exactExisting = type(saved_keybindings[profileName]) == "table" and not KBP_IsReservedName(profileName);
    local collision = KBP_FindCaseInsensitiveCollision(profileName, exactExisting and profileName or nil);
    if collision then KBP_Print("A profile already exists with the same name using different capitalization: "..collision, 1, 0.2, 0.2); return false; end
    if exactExisting and KBP_IsProfileProtected(profileName) then KBP_Print("Cannot overwrite protected profile: "..profileName, 1, 0.2, 0.2); return false; end

    local set = KBP_TargetToBindingSet(KBP_BindingTarget);
    if InCombatLockdown and InCombatLockdown() and set ~= KBP_GetCurrentBindingSetSafe() then KBP_Print("Cannot inspect another binding set during combat.", 1, 0.2, 0.2); return false; end
    local ctx, err = KBP_BeginBindingContext(set);
    if not ctx then KBP_Print(err, 1, 0.2, 0.2); return false; end

    local snapshot = KBP_MakeSnapshotFromMap(ctx.targetMap, profileName, set);
    local endOk, endErr = KBP_EndBindingContext(ctx);
    if not endOk then KBP_Print("Profile captured, but the previous binding set could not be restored: "..tostring(endErr), 1, 0.2, 0.2); return false; end

    if exactExisting then KBP_AddProfileRevision(profileName, "before profile overwrite"); end
    saved_keybindings[profileName] = snapshot;
    local commands, keys = KBP_CountKeys(snapshot);
    KBP_Print("Saved '"..profileName.."' ("..commands.." actions, "..keys.." keys, set: "..KBP_BindingSetName(set)..").");
    return true;
end

local function KBP_DeleteProfile(profileName)
    KBP_EnsureDB();
    local resolved, why = KBP_ResolveProfileName(profileName);
    if not resolved then KBP_Print(why == "ambiguous" and "Profile name is ambiguous by case." or "Profile not found: "..tostring(profileName), 1, 0.2, 0.2); return false; end
    if KBP_IsProfileProtected(resolved) then KBP_Print("Cannot delete protected profile: "..resolved, 1, 0.2, 0.2); return false; end
    KBP_AddProfileRevision(resolved, "before profile delete");
    saved_keybindings[resolved] = nil;
    if KBP_SelectedProfile == resolved then KBP_SelectedProfile = nil; end
    KBP_Print("Deleted profile: "..resolved..". Its previous revision can be recovered with Undo Profile.");
    return true;
end

local function KBP_CopyProfile(srcName, dstName)
    KBP_EnsureDB();
    local srcResolved = KBP_ResolveProfileName(srcName);
    dstName = KBP_Trim(dstName);
    if not srcResolved or dstName == "" then KBP_Print("Copy needs a valid source and destination name.", 1, 0.2, 0.2); return false; end
    if KBP_IsReservedName(dstName) then KBP_Print("Profile names cannot start with __.", 1, 0.2, 0.2); return false; end
    local collision = KBP_FindCaseInsensitiveCollision(dstName, nil);
    if collision then KBP_Print("Destination already exists (case-insensitive): "..collision, 1, 0.2, 0.2); return false; end
    saved_keybindings[dstName] = KBP_UpgradeProfile(KBP_CopyTable(saved_keybindings[srcResolved]), dstName);
    saved_keybindings[dstName].__meta.Name = dstName;
    saved_keybindings[dstName].__meta.CopiedFrom = srcResolved;
    saved_keybindings[dstName].__meta.Date = KBP_DateString();
    KBP_Print("Copied '"..srcResolved.."' to '"..dstName.."'.");
    return true;
end

local function KBP_RenameProfile(srcName, dstName)
    KBP_EnsureDB();
    local srcResolved = KBP_ResolveProfileName(srcName);
    dstName = KBP_Trim(dstName);
    if not srcResolved or dstName == "" then KBP_Print("Rename needs a valid old and new name.", 1, 0.2, 0.2); return false; end
    if KBP_IsReservedName(dstName) then KBP_Print("Profile names cannot start with __.", 1, 0.2, 0.2); return false; end
    if KBP_IsProfileProtected(srcResolved) then KBP_Print("Cannot rename protected profile: "..srcResolved, 1, 0.2, 0.2); return false; end
    local collision = KBP_FindCaseInsensitiveCollision(dstName, srcResolved);
    if collision then KBP_Print("Destination already exists (case-insensitive): "..collision, 1, 0.2, 0.2); return false; end
    KBP_AddProfileRevision(srcResolved, "before profile rename");
    saved_keybindings[dstName] = saved_keybindings[srcResolved];
    saved_keybindings[srcResolved] = nil;
    saved_keybindings[dstName].__meta = saved_keybindings[dstName].__meta or {};
    saved_keybindings[dstName].__meta.Name = dstName;
    saved_keybindings[dstName].__meta.RenamedFrom = srcResolved;
    saved_keybindings[dstName].__meta.Date = KBP_DateString();
    KBP_SelectedProfile = dstName;
    KBP_Print("Renamed '"..srcResolved.."' to '"..dstName.."'.");
    return true;
end

local function KBP_ClearProfiles()
    KBP_EnsureDB();
    local record = { Date = KBP_DateString(), Reason = "before clearing saved profiles", Profiles = {} };
    local removed, keptProtected = 0, 0;
    for name, value in pairs(saved_keybindings) do
        if type(name) == "string" and not KBP_IsReservedName(name) and type(value) == "table" then
            if KBP_IsProfileProtected(name) then
                keptProtected = keptProtected + 1;
            else
                record.Profiles[name] = KBP_CopyTable(value);
                removed = removed + 1;
            end
        end
    end
    if removed == 0 then KBP_Print("No unprotected profiles to clear. Existing clear-backup history was preserved."); return true; end

    local backups = saved_keybindings[CLEAR_BACKUPS_KEY];
    backups[#backups + 1] = record;
    while #backups > MAX_CLEAR_BACKUPS do table.remove(backups, 1); end

    for name in pairs(record.Profiles) do saved_keybindings[name] = nil; end
    KBP_SelectedProfile = nil;
    KBP_Print("Cleared "..removed.." saved profiles. Current keybindings and keybinding restore point were not changed. Protected profiles kept: "..keptProtected..". Clear-backup history: "..#backups.."/"..MAX_CLEAR_BACKUPS..".");
    return true;
end

local function KBP_RestoreProfileBackup()
    KBP_EnsureDB();
    local backups = saved_keybindings[CLEAR_BACKUPS_KEY];
    local backup = backups[#backups];
    if type(backup) ~= "table" or type(backup.Profiles) ~= "table" then KBP_Print("No cleared-profile backup is available.", 1, 0.2, 0.2); return false; end
    local restored, skipped = 0, 0;
    for name, value in pairs(backup.Profiles) do
        if type(name) == "string" and type(value) == "table" then
            local collision = KBP_FindCaseInsensitiveCollision(name, nil);
            if collision then
                skipped = skipped + 1;
            else
                saved_keybindings[name] = KBP_UpgradeProfile(KBP_CopyTable(value), name);
                restored = restored + 1;
            end
        end
    end
    KBP_Print("Restored "..restored.." profiles from clear backup dated "..tostring(backup.Date or "unknown")..". Skipped "..skipped.." existing/protected name collisions; nothing was overwritten.");
    return restored > 0;
end

-- Restore / preview ---------------------------------------------------------

local function KBP_ApplyProfile(profileName, exact, target)
    KBP_EnsureDB();
    local profile = nil;
    local resolved = profileName;
    if profileName == RESTORE_KEY then
        profile = saved_keybindings[RESTORE_KEY];
    else
        profile, resolved = KBP_GetProfile(profileName);
    end
    if type(profile) ~= "table" then KBP_Print("Profile not found: "..tostring(profileName), 1, 0.2, 0.2); return false; end
    if InCombatLockdown and InCombatLockdown() then KBP_Print("Cannot restore keybindings during combat.", 1, 0.2, 0.2); return false; end

    local set = KBP_TargetToBindingSet(target or KBP_BindingTarget, profile);
    local ctx, err = KBP_BeginBindingContext(set);
    if not ctx then KBP_Print(err, 1, 0.2, 0.2); return false; end

    local desired, errors = KBP_ValidateProfile(profile);
    if #errors > 0 then
        KBP_EndBindingContext(ctx);
        KBP_Print("Restore blocked: "..table.concat(errors, "; "), 1, 0.2, 0.2);
        return false;
    end

    local beforeSnapshot = KBP_MakeSnapshotFromMap(ctx.targetMap, "Restore Point", set, "before restoring "..tostring(resolved));
    local ok, _, expected, _, failures, mismatches, unverified = KBP_ApplyKeyMapRaw(desired, exact);
    if not ok then
        local rollbackOk, _, _, _, rollbackFailures, rollbackMismatch = KBP_ApplyKeyMapRaw(ctx.targetMap, true);
        KBP_EndBindingContext(ctx);
        KBP_PrintVerificationDetails("Apply failure details", failures, 10);
        KBP_PrintVerificationDetails("Verification mismatch details", mismatches, 10);
        if not rollbackOk then
            KBP_PrintVerificationDetails("Rollback apply failure details", rollbackFailures, 10);
            KBP_PrintVerificationDetails("Rollback verification mismatch details", rollbackMismatch, 10);
        end
        KBP_Print("Restore failed before saving ("..#failures.." apply failures, "..#mismatches.." real verification mismatches). Rollback "..(rollbackOk and "succeeded" or ("FAILED: "..#rollbackFailures.." apply failures, "..#rollbackMismatch.." mismatches"))..".", 1, 0.2, 0.2);
        return false;
    end

    SaveBindings(set);
    if LoadBindings then
        LoadBindings(set);
        local persisted = KBP_CaptureKeyMap(expected);
        local persistenceMismatch, persistenceUnverified = KBP_CompareMaps(expected, persisted);
        if #persistenceMismatch > 0 then
            local rollbackOk = KBP_ApplyKeyMapRaw(ctx.targetMap, true);
            SaveBindings(set);
            if LoadBindings then LoadBindings(set); end
            KBP_EndBindingContext(ctx);
            KBP_PrintVerificationDetails("Persistence mismatch details", persistenceMismatch, 10);
            KBP_Print("Restore verification failed after SaveBindings; original target bindings were rolled back"..(rollbackOk and "." or " with rollback errors.") , 1, 0.2, 0.2);
            return false;
        end
        if persistenceUnverified and #persistenceUnverified > 0 then
            unverified = KBP_AppendUniqueLines(unverified, persistenceUnverified);
        end
    end

    KBP_SetRestorePoint(beforeSnapshot, "before restoring "..tostring(resolved));
    local endOk, endErr = KBP_EndBindingContext(ctx);
    if not endOk then
        KBP_Print("Bindings were saved successfully, but restoring the previously active in-memory binding set failed: "..tostring(endErr), 1, 0.2, 0.2);
        return false;
    end

    local verifiedText = KBP_MapKeyCount(desired).." profile keys processed";
    if unverified and #unverified > 0 then
        verifiedText = verifiedText.."; "..#unverified.." custom-action readbacks were not exposed by WotLK APIs but had no contradictory result";
    else
        verifiedText = verifiedText.." and verified";
    end
    KBP_Print((exact and "Exact restored" or "Merge restored").." '"..tostring(resolved).."' to "..KBP_BindingSetName(set).." bindings. "..verifiedText.."; automatic rollback was not needed.");
    return true;
end

local function KBP_RestoreLast()
    KBP_EnsureDB();
    if type(saved_keybindings[RESTORE_KEY]) ~= "table" then KBP_Print("No keybinding restore point available.", 1, 0.2, 0.2); return false; end
    return KBP_ApplyProfile(RESTORE_KEY, true, "profile");
end

local function KBP_AddPreviewSection(lines, title, entries, emptyText, limit)
    limit = limit or 35;
    lines[#lines + 1] = title;
    if #entries == 0 then
        lines[#lines + 1] = "  "..(emptyText or "none");
    else
        for i = 1, #entries do if i <= limit then lines[#lines + 1] = "  "..entries[i]; end end
        if #entries > limit then lines[#lines + 1] = "  ..."..(#entries - limit).." more"; end
    end
    lines[#lines + 1] = "";
end

local function KBP_BuildPreview(profileName, exact, target)
    KBP_EnsureDB();
    local profile, resolved = KBP_GetProfile(profileName);
    if type(profile) ~= "table" then return "Profile not found: "..tostring(profileName); end
    local set = KBP_TargetToBindingSet(target or KBP_BindingTarget, profile);
    if InCombatLockdown and InCombatLockdown() and set ~= KBP_GetCurrentBindingSetSafe() then return "Cannot inspect another binding set during combat."; end

    local ctx, err = KBP_BeginBindingContext(set);
    if not ctx then return "Preview unavailable: "..tostring(err); end
    local desired, errors = KBP_ValidateProfile(profile);
    local current = ctx.targetMap;
    local endOk, endErr = KBP_EndBindingContext(ctx);
    if not endOk then return "Preview captured, but restoring the previously active set failed: "..tostring(endErr); end

    local lines = {};
    local commands, keys = KBP_CountKeys(profile);
    lines[#lines + 1] = "Preview for: "..resolved..(KBP_IsProfileProtected(resolved) and "  [PROTECTED]" or "");
    lines[#lines + 1] = "Profile: "..commands.." actions, "..keys.." keys | Schema "..tostring(profile.__meta and profile.__meta.SchemaVersion or 1);
    lines[#lines + 1] = "Target set: "..KBP_BindingSetName(set);
    if profile.__meta then lines[#lines + 1] = "Saved: "..tostring(profile.__meta.Date or "unknown"); end
    lines[#lines + 1] = "Restore mode: "..(exact and "EXACT" or "MERGE");
    lines[#lines + 1] = "";

    if #errors > 0 then
        KBP_AddPreviewSection(lines, "BLOCKING PROFILE ERRORS:", errors, "none", 50);
        return table.concat(lines, "\n");
    end

    local expected = exact and KBP_CopyMap(desired) or KBP_CopyMap(current);
    if not exact then for key, action in pairs(desired) do expected[key] = action; end end
    local changed, added, cleared, unchanged = {}, {}, {}, 0;
    local all = KBP_UnionKeys(current, expected);
    local sorted = {};
    for key in pairs(all) do sorted[#sorted + 1] = key; end
    table.sort(sorted);
    for i = 1, #sorted do
        local key = sorted[i];
        local before, after = current[key], expected[key];
        if before == after then unchanged = unchanged + 1;
        elseif before and after then changed[#changed + 1] = key..": "..before.." -> "..after;
        elseif after then added[#added + 1] = key..": "..after;
        else cleared[#cleared + 1] = key..": "..before; end
    end

    KBP_AddPreviewSection(lines, "Changed/reassigned keys:", changed, "none");
    KBP_AddPreviewSection(lines, "Newly bound keys:", added, "none");
    if exact then KBP_AddPreviewSection(lines, "Cleared by exact restore:", cleared, "none"); end
    lines[#lines + 1] = "Summary: "..#changed.." changed, "..#added.." added, "..(exact and #cleared or 0).." cleared, "..unchanged.." unchanged.";
    lines[#lines + 1] = "Safety: restore is transactional; WotLK key aliases are normalized, custom addon actions use tolerant readback, and real apply/persistence mismatches trigger rollback.";
    return table.concat(lines, "\n");
end

local function KBP_ListProfiles()
    local names = KBP_GetProfileNames(false);
    KBP_Print("Saved profiles: "..(#names > 0 and table.concat(names, ", ") or "none"));
end

local function KBP_SplitArgs(str)
    local result = {};
    str = tostring(str or "");
    local i, n = 1, string.len(str);
    while i <= n do
        while i <= n and string.match(string.sub(str, i, i), "%s") do i = i + 1; end
        if i > n then break; end
        local ch = string.sub(str, i, i);
        if ch == '"' then
            local j = i + 1;
            while j <= n and string.sub(str, j, j) ~= '"' do j = j + 1; end
            result[#result + 1] = string.sub(str, i + 1, j - 1);
            i = j + 1;
        else
            local j = i;
            while j <= n and not string.match(string.sub(str, j, j), "%s") do j = j + 1; end
            result[#result + 1] = string.sub(str, i, j - 1);
            i = j;
        end
    end
    return result;
end

local function KBP_Usage()
    KBP_Print("Key Bindings Profiler WotLK v"..KBP_VERSION);
    print("/kbp - Open GUI");
    print("/kbp save <profile>");
    print("/kbp restore <profile> - Transactional exact restore");
    print("/kbp merge <profile> - Transactional merge restore");
    print("/kbp preview <profile>");
    print("/kbp export <profile> - Put safe "..EXPORT_FORMAT.." string in GUI box");
    print("GUI import: paste "..EXPORT_FORMAT.." or legacy KBP_WOTLK_1 string into the preview box and click Import");
    print("/kbp protect <profile> | /kbp unlock <profile>");
    print("/kbp filter <text>");
    print("/kbp restorelast - Restore/toggle last keybinding restore point");
    print("/kbp undo <profile> - Recover latest overwritten/deleted/renamed profile revision");
    print("/kbp copy <old> <new> | /kbp rename <old> <new> | /kbp delete <profile>");
    print("/kbp list");
    print("/kbp clear - Clear unprotected saved profiles only");
    print("/kbp restoreprofiles - Restore missing profiles from latest clear backup without overwriting existing profiles");
    print("/kbp target current|account|character");
    print("Quoted names are supported, e.g. /kbp save \"Raid Keys\"");
end

-- GUI ----------------------------------------------------------------------

local function KBP_SetPreview(text)
    if UI and UI.previewBox then UI.previewBox:SetText(text or ""); UI.previewBox:SetCursorPosition(0); end
end

local function KBP_UpdateBindingTargetButton()
    if UI and UI.targetButton then UI.targetButton:SetText("Target: "..KBP_GetTargetLabel()); end
    if UI and UI.statusTarget then UI.statusTarget:SetText("Target: "..KBP_GetTargetLabel()); end
end

local function KBP_UpdateProtectButton()
    if UI and UI.protectButton then
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile;
        UI.protectButton:SetText(KBP_IsProfileProtected(name) and "Unlock" or "Protect");
    end
end

local function KBP_RefreshProfileList()
    if not UI then return; end
    local names, allNames = KBP_GetFilteredProfileNames(false);
    local visible = UI.profileButtons and #UI.profileButtons or 0;
    if KBP_ListOffset > math.max(0, #names - visible) then KBP_ListOffset = math.max(0, #names - visible); end
    if KBP_ListOffset < 0 then KBP_ListOffset = 0; end
    for i = 1, visible do
        local name = names[KBP_ListOffset + i];
        local btn = UI.profileButtons[i];
        if name then
            btn.profileName = name;
            btn:SetText((KBP_IsProfileProtected(name) and "[P] " or "")..name);
            if btn.KBP_SetSelected then btn:KBP_SetSelected(name == KBP_SelectedProfile); end
            btn:Show();
        else
            btn.profileName = nil;
            btn:SetText("");
            if btn.KBP_SetSelected then btn:KBP_SetSelected(false); end
            btn:Hide();
        end
    end
    if UI.profileCountLabel then
        if KBP_Trim(KBP_ProfileFilter) ~= "" and allNames then UI.profileCountLabel:SetText(#names.."/"..#allNames.." profiles");
        else UI.profileCountLabel:SetText(#names.." profiles"); end
    end
    if UI.profileScrollBar then
        local maxOffset = math.max(0, #names - visible);
        UI.updatingProfileScrollBar = true;
        UI.profileScrollBar:SetMinMaxValues(0, maxOffset);
        UI.profileScrollBar:SetValueStep(1);
        UI.profileScrollBar:SetValue(KBP_ListOffset);
        if maxOffset > 0 then UI.profileScrollBar:Show(); else UI.profileScrollBar:Hide(); end
        UI.updatingProfileScrollBar = false;
    end
end

local function KBP_SelectProfile(name)
    KBP_SelectedProfile = name;
    if UI then
        if UI.nameBox then UI.nameBox:SetText(name or ""); end
        if UI.newNameBox then UI.newNameBox:SetText(""); end
        local profile = name and saved_keybindings and saved_keybindings[name] or nil;
        if profile and UI.infoLabel then
            local c, k = KBP_CountKeys(profile);
            local dateText = profile.__meta and profile.__meta.Date or "unknown";
            local setText = profile.__meta and KBP_BindingSetName(profile.__meta.BindingSet) or "unknown";
            UI.infoLabel:SetText("Selected: "..name..(KBP_IsProfileProtected(name) and " [PROTECTED]" or "").."\n"..c.." actions, "..k.." keys\nSaved: "..dateText.."\nPreferred set: "..setText.." | Schema "..tostring(profile.__meta and profile.__meta.SchemaVersion or 1));
            if UI.statusSelected then UI.statusSelected:SetText("Selected: "..name.."  |  "..c.." actions / "..k.." keys"); end
            if UI.previewProfileLabel then UI.previewProfileLabel:SetText(name..(KBP_IsProfileProtected(name) and "  [PROTECTED]" or "")); end
            KBP_SetPreview(KBP_BuildPreview(name, UI.exactCheck and UI.exactCheck:GetChecked(), KBP_BindingTarget));
        elseif UI.infoLabel then
            UI.infoLabel:SetText("Selected: none");
            if UI.statusSelected then UI.statusSelected:SetText("No profile selected"); end
            if UI.previewProfileLabel then UI.previewProfileLabel:SetText("No profile selected"); end
            KBP_SetPreview("");
        end
        KBP_RefreshProfileList();
        KBP_UpdateProtectButton();
    end
end

local KBP_THEME = {
    backdrop = {0.035, 0.040, 0.047, 0.985},
    title = {0.050, 0.058, 0.068, 1.0},
    sidebar = {0.045, 0.052, 0.061, 1.0},
    panel = {0.065, 0.073, 0.084, 0.985},
    panelAlt = {0.078, 0.088, 0.100, 0.985},
    input = {0.025, 0.030, 0.036, 0.98},
    border = {0.18, 0.20, 0.23, 1.0},
    borderSoft = {0.12, 0.14, 0.16, 1.0},
    accent = {0.15, 0.68, 0.86, 1.0},
    accentHover = {0.22, 0.78, 0.98, 1.0},
    accentDark = {0.08, 0.30, 0.39, 1.0},
    text = {0.92, 0.94, 0.96, 1.0},
    muted = {0.55, 0.59, 0.64, 1.0},
    success = {0.24, 0.72, 0.44, 1.0},
    warning = {0.92, 0.68, 0.22, 1.0},
    danger = {0.82, 0.25, 0.27, 1.0},
};

local KBP_BLANK = "Interface\\Buttons\\WHITE8X8";

local function KBP_UnpackColor(color)
    return color[1], color[2], color[3], color[4] or 1;
end

local function KBP_SetBackdrop(frame, background, border)
    frame:SetBackdrop({
        bgFile = KBP_BLANK,
        edgeFile = KBP_BLANK,
        tile = false,
        tileSize = 0,
        edgeSize = 1,
        insets = {left = 1, right = 1, top = 1, bottom = 1},
    });
    frame:SetBackdropColor(KBP_UnpackColor(background or KBP_THEME.panel));
    frame:SetBackdropBorderColor(KBP_UnpackColor(border or KBP_THEME.border));
end

local function KBP_CreatePanel(parent, x, y, width, height, background, border)
    local panel = CreateFrame("Frame", nil, parent);
    panel:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y);
    panel:SetWidth(width);
    panel:SetHeight(height);
    KBP_SetBackdrop(panel, background or KBP_THEME.panel, border or KBP_THEME.borderSoft);
    return panel;
end

local function KBP_CreateLabel(parent, text, x, y, width, font, color)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall");
    fs:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y);
    if width then fs:SetWidth(width); fs:SetJustifyH("LEFT"); end
    fs:SetText(text or "");
    fs:SetTextColor(KBP_UnpackColor(color or KBP_THEME.text));
    return fs;
end

local function KBP_CreateSectionTitle(parent, text, x, y, width)
    local fs = KBP_CreateLabel(parent, text, x, y, width, "GameFontNormal", KBP_THEME.text);
    local line = parent:CreateTexture(nil, "ARTWORK");
    line:SetTexture(KBP_BLANK);
    line:SetVertexColor(KBP_UnpackColor(KBP_THEME.accent));
    line:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y - 19);
    line:SetWidth(width or 200);
    line:SetHeight(1);
    return fs;
end

local function KBP_ButtonColors(kind)
    if kind == "primary" then return KBP_THEME.accentDark, KBP_THEME.accentHover, KBP_THEME.accent; end
    if kind == "danger" then return {0.22, 0.07, 0.08, 1}, {0.38, 0.09, 0.10, 1}, KBP_THEME.danger; end
    if kind == "success" then return {0.07, 0.20, 0.12, 1}, {0.08, 0.31, 0.17, 1}, KBP_THEME.success; end
    if kind == "nav" then return KBP_THEME.sidebar, KBP_THEME.panelAlt, KBP_THEME.borderSoft; end
    if kind == "list" then return KBP_THEME.panel, KBP_THEME.panelAlt, KBP_THEME.borderSoft; end
    return KBP_THEME.panelAlt, {0.11, 0.13, 0.15, 1}, KBP_THEME.border;
end

local function KBP_CreateButton(parent, text, width, height, x, y, onClick, kind)
    local normal, hover, edge = KBP_ButtonColors(kind);
    local b = CreateFrame("Button", nil, parent);
    b:SetWidth(width);
    b:SetHeight(height);
    b:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y);
    KBP_SetBackdrop(b, normal, edge);

    local label = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall");
    label:SetPoint("LEFT", b, "LEFT", 8, 0);
    label:SetPoint("RIGHT", b, "RIGHT", -8, 0);
    label:SetJustifyH("CENTER");
    label:SetText(text or "");
    label:SetTextColor(KBP_UnpackColor(KBP_THEME.text));
    b:SetFontString(label);
    b.label = label;
    b.KBP_NormalColor = normal;
    b.KBP_HoverColor = hover;
    b.KBP_EdgeColor = edge;
    b.KBP_Selected = false;

    b:SetScript("OnEnter", function(self)
        if not self.KBP_Selected then self:SetBackdropColor(KBP_UnpackColor(self.KBP_HoverColor)); end
        self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.accent));
    end);
    b:SetScript("OnLeave", function(self)
        if not self.KBP_Selected then self:SetBackdropColor(KBP_UnpackColor(self.KBP_NormalColor)); end
        self:SetBackdropBorderColor(KBP_UnpackColor(self.KBP_Selected and KBP_THEME.accent or self.KBP_EdgeColor));
    end);
    b:SetScript("OnMouseDown", function(self) if not self.KBP_Selected then self:SetBackdropColor(KBP_UnpackColor(KBP_THEME.accentDark)); end end);
    b:SetScript("OnMouseUp", function(self)
        if not self.KBP_Selected then self:SetBackdropColor(KBP_UnpackColor(self.KBP_HoverColor)); end
    end);
    b:SetScript("OnClick", onClick);

    function b:KBP_SetSelected(selected)
        self.KBP_Selected = selected and true or false;
        if self.KBP_Selected then
            self:SetBackdropColor(KBP_UnpackColor(KBP_THEME.accentDark));
            self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.accent));
            self.label:SetTextColor(KBP_UnpackColor(KBP_THEME.accentHover));
        else
            self:SetBackdropColor(KBP_UnpackColor(self.KBP_NormalColor));
            self:SetBackdropBorderColor(KBP_UnpackColor(self.KBP_EdgeColor));
            self.label:SetTextColor(KBP_UnpackColor(KBP_THEME.text));
        end
    end

    return b;
end

local function KBP_CreateEditBox(parent, width, height, x, y)
    local e = CreateFrame("EditBox", nil, parent);
    e:SetWidth(width);
    e:SetHeight(height);
    e:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y);
    e:SetAutoFocus(false);
    if ChatFontNormal then e:SetFontObject(ChatFontNormal); elseif GameFontHighlightSmall then e:SetFontObject(GameFontHighlightSmall); end
    e:SetTextColor(KBP_UnpackColor(KBP_THEME.text));
    e:SetJustifyH("LEFT");
    if e.SetTextInsets then e:SetTextInsets(7, 7, 0, 0); end
    KBP_SetBackdrop(e, KBP_THEME.input, KBP_THEME.border);
    e:SetScript("OnEscapePressed", function(self) self:ClearFocus(); end);
    e:SetScript("OnEnterPressed", function(self) self:ClearFocus(); end);
    e:SetScript("OnEditFocusGained", function(self) self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.accent)); end);
    e:SetScript("OnEditFocusLost", function(self) self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.border)); end);
    return e;
end

local function KBP_CreateCheck(parent, text, x, y, checked, onClick)
    local c = CreateFrame("CheckButton", nil, parent);
    c:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y);
    c:SetWidth(18);
    c:SetHeight(18);
    KBP_SetBackdrop(c, KBP_THEME.input, KBP_THEME.border);
    c:SetChecked(checked and true or false);

    c.mark = c:CreateTexture(nil, "ARTWORK");
    c.mark:SetTexture(KBP_BLANK);
    c.mark:SetVertexColor(KBP_UnpackColor(KBP_THEME.accent));
    c.mark:SetPoint("TOPLEFT", c, "TOPLEFT", 4, -4);
    c.mark:SetPoint("BOTTOMRIGHT", c, "BOTTOMRIGHT", -4, 4);
    if c:GetChecked() then c.mark:Show(); else c.mark:Hide(); end

    c.text = c:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall");
    c.text:SetPoint("LEFT", c, "RIGHT", 7, 0);
    c.text:SetText(text or "");
    c.text:SetTextColor(KBP_UnpackColor(KBP_THEME.text));

    c:SetScript("OnEnter", function(self) self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.accent)); end);
    c:SetScript("OnLeave", function(self) self:SetBackdropBorderColor(KBP_UnpackColor(KBP_THEME.border)); end);
    c:SetScript("OnClick", function(self)
        if self:GetChecked() then self.mark:Show(); else self.mark:Hide(); end
        if onClick then onClick(self); end
    end);
    return c;
end

local function KBP_CreateInfoCard(parent, titleText, bodyText, x, y, width, height, tone)
    local card = KBP_CreatePanel(parent, x, y, width, height, KBP_THEME.panelAlt, KBP_THEME.borderSoft);
    local toneColor = tone or KBP_THEME.accent;
    local bar = card:CreateTexture(nil, "ARTWORK");
    bar:SetTexture(KBP_BLANK);
    bar:SetVertexColor(KBP_UnpackColor(toneColor));
    bar:SetPoint("TOPLEFT", card, "TOPLEFT", 0, 0);
    bar:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 0, 0);
    bar:SetWidth(3);
    local title = KBP_CreateLabel(card, titleText, 13, -10, width - 24, "GameFontNormal", toneColor);
    local body = KBP_CreateLabel(card, bodyText, 13, -31, width - 24, "GameFontHighlightSmall", KBP_THEME.muted);
    body:SetJustifyV("TOP");
    return card, title, body;
end

local KBP_ShowPage;

local function KBP_CreateNavButton(parent, text, y, pageName)
    local b = KBP_CreateButton(parent, text, 140, 32, 14, y, function() KBP_ShowPage(pageName); end, "nav");
    b.label:SetJustifyH("LEFT");
    b.label:ClearAllPoints();
    b.label:SetPoint("LEFT", b, "LEFT", 15, 0);
    b.label:SetPoint("RIGHT", b, "RIGHT", -8, 0);
    b.KBP_PageName = pageName;
    return b;
end

KBP_ShowPage = function(pageName)
    if not UI or not UI.pages then return; end
    if not UI.pages[pageName] then pageName = "profiles"; end
    UI.activePage = pageName;
    for name, page in pairs(UI.pages) do
        if name == pageName then page:Show(); else page:Hide(); end
    end
    if UI.navButtons then
        for name, button in pairs(UI.navButtons) do button:KBP_SetSelected(name == pageName); end
    end
    if pageName == "workbench" and KBP_SelectedProfile then
        KBP_SetPreview(KBP_BuildPreview(KBP_SelectedProfile, UI.exactCheck and UI.exactCheck:GetChecked(), KBP_BindingTarget));
    end
end

local function KBP_CreateGUI()
    if UI and UI.frame then return UI.frame; end
    UI = {};

    local f = CreateFrame("Frame", "KBP_MainFrame", UIParent);
    UI.frame = f;
    f:SetWidth(920);
    f:SetHeight(620);
    f:SetPoint("CENTER");
    f:SetFrameStrata("DIALOG");
    f:SetMovable(true);
    f:EnableMouse(true);
    if f.SetClampedToScreen then f:SetClampedToScreen(true); end
    KBP_SetBackdrop(f, KBP_THEME.backdrop, {0.08, 0.09, 0.10, 1});
    f:Hide();

    local shadow = CreateFrame("Frame", nil, f);
    shadow:SetPoint("TOPLEFT", f, "TOPLEFT", -4, 4);
    shadow:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 4, -4);
    shadow:SetFrameLevel(math.max(0, f:GetFrameLevel() - 1));
    KBP_SetBackdrop(shadow, {0, 0, 0, 0.55}, {0, 0, 0, 0.80});
    UI.shadow = shadow;

    local titleBar = CreateFrame("Frame", nil, f);
    titleBar:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1);
    titleBar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1);
    titleBar:SetHeight(50);
    KBP_SetBackdrop(titleBar, KBP_THEME.title, KBP_THEME.borderSoft);
    titleBar:EnableMouse(true);
    titleBar:RegisterForDrag("LeftButton");
    titleBar:SetScript("OnDragStart", function() f:StartMoving(); end);
    titleBar:SetScript("OnDragStop", function() f:StopMovingOrSizing(); end);

    local accentLine = titleBar:CreateTexture(nil, "ARTWORK");
    accentLine:SetTexture(KBP_BLANK);
    accentLine:SetVertexColor(KBP_UnpackColor(KBP_THEME.accent));
    accentLine:SetPoint("BOTTOMLEFT", titleBar, "BOTTOMLEFT", 0, 0);
    accentLine:SetPoint("BOTTOMRIGHT", titleBar, "BOTTOMRIGHT", 0, 0);
    accentLine:SetHeight(2);

    local logo = KBP_CreateLabel(titleBar, "KBP", 16, -11, 48, "GameFontNormalLarge", KBP_THEME.accentHover);
    logo:SetJustifyH("CENTER");
    local title = KBP_CreateLabel(titleBar, "Key Bindings Profiler", 77, -8, 300, "GameFontNormalLarge", KBP_THEME.text);
    local subtitle = KBP_CreateLabel(titleBar, "Standalone profile manager  |  WotLK 3.3.5a  |  v"..KBP_VERSION, 78, -29, 390, "GameFontDisableSmall", KBP_THEME.muted);

    local close = KBP_CreateButton(titleBar, "X", 30, 26, 878, -11, function() f:Hide(); end, "danger");
    close.label:SetJustifyH("CENTER");

    local sidebar = CreateFrame("Frame", nil, f);
    sidebar:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -51);
    sidebar:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 29);
    sidebar:SetWidth(168);
    KBP_SetBackdrop(sidebar, KBP_THEME.sidebar, KBP_THEME.borderSoft);
    UI.sidebar = sidebar;

    KBP_CreateLabel(sidebar, "NAVIGATION", 15, -18, 135, "GameFontDisableSmall", KBP_THEME.muted);
    UI.navButtons = {};
    UI.navButtons.profiles = KBP_CreateNavButton(sidebar, "Profiles", -40, "profiles");
    UI.navButtons.workbench = KBP_CreateNavButton(sidebar, "Workbench", -78, "workbench");
    UI.navButtons.recovery = KBP_CreateNavButton(sidebar, "Recovery", -116, "recovery");
    UI.navButtons.help = KBP_CreateNavButton(sidebar, "Help / About", -154, "help");

    local targetCard = KBP_CreatePanel(sidebar, 14, -378, 140, 92, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateLabel(targetCard, "BINDING TARGET", 10, -10, 118, "GameFontDisableSmall", KBP_THEME.muted);
    UI.targetButton = KBP_CreateButton(targetCard, "Target: Current", 118, 28, 10, -31, function()
        if KBP_BindingTarget == "current" then KBP_BindingTarget = "account";
        elseif KBP_BindingTarget == "account" then KBP_BindingTarget = "character";
        else KBP_BindingTarget = "current"; end
        KBP_UpdateBindingTargetButton();
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile or "";
        if name ~= "" then KBP_SetPreview(KBP_BuildPreview(name, UI.exactCheck and UI.exactCheck:GetChecked(), KBP_BindingTarget)); end
    end, "primary");
    UI.targetHint = KBP_CreateLabel(targetCard, "click to cycle", 10, -64, 118, "GameFontDisableSmall", KBP_THEME.muted);
    UI.targetHint:SetJustifyH("CENTER");
    KBP_UpdateBindingTargetButton();

    KBP_CreateLabel(sidebar, "Fork maintained by", 15, -492, 135, "GameFontDisableSmall", KBP_THEME.muted);
    KBP_CreateLabel(sidebar, "Sinus_Iridum", 15, -508, 135, "GameFontNormalSmall", KBP_THEME.text);
    KBP_CreateLabel(sidebar, "Forked from v1.2", 15, -529, 135, "GameFontDisableSmall", KBP_THEME.muted);

    local content = CreateFrame("Frame", nil, f);
    content:SetPoint("TOPLEFT", f, "TOPLEFT", 180, -64);
    content:SetWidth(728);
    content:SetHeight(516);
    UI.content = content;
    UI.pages = {};

    local footer = CreateFrame("Frame", nil, f);
    footer:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1);
    footer:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 1);
    footer:SetHeight(28);
    KBP_SetBackdrop(footer, KBP_THEME.title, KBP_THEME.borderSoft);
    UI.statusSelected = KBP_CreateLabel(footer, "No profile selected", 12, -8, 510, "GameFontDisableSmall", KBP_THEME.muted);
    UI.statusTarget = KBP_CreateLabel(footer, "Target: "..KBP_GetTargetLabel(), 530, -8, 180, "GameFontDisableSmall", KBP_THEME.muted);
    UI.statusTarget:SetJustifyH("RIGHT");
    local buildText = KBP_CreateLabel(footer, "v"..KBP_VERSION, 820, -8, 78, "GameFontDisableSmall", KBP_THEME.accent);
    buildText:SetJustifyH("RIGHT");

    -- Profiles page ---------------------------------------------------------
    local profilesPage = CreateFrame("Frame", nil, content);
    profilesPage:SetAllPoints(content);
    UI.pages.profiles = profilesPage;

    local listCard = KBP_CreatePanel(profilesPage, 0, 0, 278, 516, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(listCard, "Profiles", 14, -14, 248);
    UI.profileCountLabel = KBP_CreateLabel(listCard, "0 profiles", 164, -15, 98, "GameFontDisableSmall", KBP_THEME.muted);
    UI.profileCountLabel:SetJustifyH("RIGHT");
    KBP_CreateLabel(listCard, "Filter", 14, -48, 45, "GameFontDisableSmall", KBP_THEME.muted);
    UI.filterBox = KBP_CreateEditBox(listCard, 198, 24, 64, -42);
    UI.filterBox:SetScript("OnTextChanged", function(self)
        KBP_ProfileFilter = KBP_Trim(self:GetText());
        KBP_ListOffset = 0;
        KBP_RefreshProfileList();
    end);

    local listFrame = CreateFrame("Frame", nil, listCard);
    UI.listFrame = listFrame;
    listFrame:SetPoint("TOPLEFT", listCard, "TOPLEFT", 14, -82);
    listFrame:SetWidth(248);
    listFrame:SetHeight(374);
    listFrame:EnableMouseWheel(true);
    listFrame:SetScript("OnMouseWheel", function(self, delta)
        if delta < 0 then KBP_ListOffset = KBP_ListOffset + 1; else KBP_ListOffset = KBP_ListOffset - 1; end
        KBP_RefreshProfileList();
    end);

    UI.profileScrollBar = CreateFrame("Slider", nil, listFrame);
    UI.profileScrollBar:SetOrientation("VERTICAL");
    UI.profileScrollBar:SetPoint("TOPRIGHT", listFrame, "TOPRIGHT", -1, -2);
    UI.profileScrollBar:SetPoint("BOTTOMRIGHT", listFrame, "BOTTOMRIGHT", -1, 2);
    UI.profileScrollBar:SetWidth(8);
    UI.profileScrollBar:SetMinMaxValues(0, 0);
    UI.profileScrollBar:SetValueStep(1);
    local track = UI.profileScrollBar:CreateTexture(nil, "BACKGROUND");
    track:SetAllPoints(UI.profileScrollBar);
    track:SetTexture(KBP_BLANK);
    track:SetVertexColor(0.02, 0.025, 0.03, 0.8);
    UI.profileScrollBar:SetThumbTexture(KBP_BLANK);
    local thumb = UI.profileScrollBar:GetThumbTexture();
    if thumb then thumb:SetVertexColor(KBP_UnpackColor(KBP_THEME.accent)); thumb:SetWidth(8); thumb:SetHeight(46); end
    UI.profileScrollBar:SetScript("OnValueChanged", function(self, value)
        if UI.updatingProfileScrollBar then return; end
        local offset = math.floor((tonumber(value) or 0) + 0.5);
        if offset ~= KBP_ListOffset then KBP_ListOffset = offset; KBP_RefreshProfileList(); end
    end);
    UI.profileScrollBar:Hide();

    UI.profileButtons = {};
    for i = 1, 14 do
        local b = KBP_CreateButton(listFrame, "", 232, 24, 0, -((i - 1) * 26), function(self)
            if self.profileName then KBP_SelectProfile(self.profileName); end
        end, "list");
        b.label:SetJustifyH("LEFT");
        b.label:ClearAllPoints();
        b.label:SetPoint("LEFT", b, "LEFT", 8, 0);
        b.label:SetPoint("RIGHT", b, "RIGHT", -6, 0);
        UI.profileButtons[i] = b;
    end

    KBP_CreateButton(listCard, "Refresh", 92, 28, 14, -473, function() KBP_RefreshProfileList(); end);
    KBP_CreateButton(listCard, "Clear Filter", 104, 28, 114, -473, function()
        KBP_ProfileFilter = "";
        UI.filterBox:SetText("");
        KBP_ListOffset = 0;
        KBP_RefreshProfileList();
    end);

    local detailCard = KBP_CreatePanel(profilesPage, 290, 0, 438, 516, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(detailCard, "Selected profile", 14, -14, 410);
    KBP_CreateLabel(detailCard, "Profile name", 14, -48, 112, "GameFontDisableSmall", KBP_THEME.muted);
    UI.nameBox = KBP_CreateEditBox(detailCard, 250, 26, 14, -66);
    UI.nameBox:SetScript("OnTextChanged", function() KBP_UpdateProtectButton(); end);
    UI.protectButton = KBP_CreateButton(detailCard, "Protect", 138, 26, 278, -66, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        if name == "" then KBP_Print("Select a profile first.", 1, 0.2, 0.2); return; end
        if KBP_SetProfileProtected(name, not KBP_IsProfileProtected(name)) then KBP_SelectProfile(KBP_ResolveProfileName(name)); end
    end, "primary");

    local infoCard = KBP_CreatePanel(detailCard, 14, -106, 402, 96, KBP_THEME.panelAlt, KBP_THEME.borderSoft);
    UI.infoLabel = KBP_CreateLabel(infoCard, "Selected: none", 12, -10, 378, "GameFontHighlightSmall", KBP_THEME.text);
    UI.infoLabel:SetJustifyV("TOP");

    KBP_CreateSectionTitle(detailCard, "Binding actions", 14, -220, 402);
    KBP_CreateButton(detailCard, "Save Snapshot", 122, 30, 14, -247, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        if KBP_SaveProfile(name) then KBP_SelectProfile(KBP_ResolveProfileName(name) or name); end
    end, "success");
    KBP_CreateButton(detailCard, "Preview", 86, 30, 146, -247, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        KBP_SetPreview(KBP_BuildPreview(name, UI.exactCheck and UI.exactCheck:GetChecked(), KBP_BindingTarget));
        KBP_ShowPage("workbench");
    end, "primary");
    KBP_CreateButton(detailCard, "Restore Exact", 116, 30, 242, -247, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        if KBP_ApplyProfile(name, true, KBP_BindingTarget) then KBP_SelectProfile(KBP_ResolveProfileName(name) or name); end
    end, "primary");
    KBP_CreateButton(detailCard, "Restore Merge", 116, 30, 14, -285, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        if KBP_ApplyProfile(name, false, KBP_BindingTarget) then KBP_SelectProfile(KBP_ResolveProfileName(name) or name); end
    end);

    local safeNote, safeTitle, safeBody = KBP_CreateInfoCard(detailCard, "Transactional restore", "Exact and Merge restores are verified. A failed operation rolls back to the pre-restore binding snapshot.", 144, -285, 272, 72, KBP_THEME.success);
    safeBody:SetWidth(245);

    KBP_CreateSectionTitle(detailCard, "Profile management", 14, -374, 402);
    KBP_CreateLabel(detailCard, "New / copy name", 14, -404, 112, "GameFontDisableSmall", KBP_THEME.muted);
    UI.newNameBox = KBP_CreateEditBox(detailCard, 208, 26, 14, -422);
    KBP_CreateButton(detailCard, "Copy", 72, 26, 234, -422, function()
        local dst = KBP_Trim(UI.newNameBox:GetText());
        if KBP_CopyProfile(KBP_Trim(UI.nameBox:GetText()), dst) then KBP_SelectProfile(KBP_ResolveProfileName(dst) or dst); end
    end);
    KBP_CreateButton(detailCard, "Rename", 96, 26, 316, -422, function()
        local dst = KBP_Trim(UI.newNameBox:GetText());
        if KBP_RenameProfile(KBP_Trim(UI.nameBox:GetText()), dst) then KBP_SelectProfile(KBP_ResolveProfileName(dst) or dst); end
    end);
    KBP_CreateButton(detailCard, "Delete", 82, 28, 14, -466, function()
        local name = KBP_Trim(UI.nameBox:GetText());
        if KBP_DeleteProfile(name) then KBP_SelectProfile(nil); KBP_RefreshProfileList(); end
    end, "danger");
    KBP_CreateButton(detailCard, "Undo Profile", 112, 28, 106, -466, function()
        local ok, restoredName = KBP_RestoreLatestProfileRevision(KBP_Trim(UI.nameBox:GetText()));
        if ok then KBP_SelectProfile(restoredName); KBP_RefreshProfileList(); end
    end);
    KBP_CreateButton(detailCard, "Open Workbench", 128, 28, 288, -466, function() KBP_ShowPage("workbench"); end, "primary");

    -- Workbench page --------------------------------------------------------
    local workbenchPage = CreateFrame("Frame", nil, content);
    workbenchPage:SetAllPoints(content);
    UI.pages.workbench = workbenchPage;

    local workHeader = KBP_CreatePanel(workbenchPage, 0, 0, 728, 88, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(workHeader, "Preview / Diff / Transfer", 14, -14, 700);
    UI.previewProfileLabel = KBP_CreateLabel(workHeader, "No profile selected", 14, -48, 310, "GameFontHighlightSmall", KBP_THEME.text);
    UI.exactCheck = KBP_CreateCheck(workHeader, "Exact preview", 340, -45, true, function()
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile;
        if name and name ~= "" then KBP_SetPreview(KBP_BuildPreview(name, UI.exactCheck:GetChecked(), KBP_BindingTarget)); end
    end);
    KBP_CreateButton(workHeader, "Refresh Preview", 128, 28, 572, -42, function()
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile or "";
        KBP_SetPreview(KBP_BuildPreview(name, UI.exactCheck:GetChecked(), KBP_BindingTarget));
    end, "primary");

    local workCard = KBP_CreatePanel(workbenchPage, 0, -100, 728, 416, KBP_THEME.panel, KBP_THEME.borderSoft);
    local scroll = CreateFrame("ScrollFrame", "KBP_PreviewScroll", workCard, "UIPanelScrollFrameTemplate");
    scroll:SetPoint("TOPLEFT", workCard, "TOPLEFT", 14, -14);
    scroll:SetWidth(690);
    scroll:SetHeight(326);
    local edit = CreateFrame("EditBox", nil, scroll);
    UI.previewBox = edit;
    edit:SetMultiLine(true);
    edit:SetAutoFocus(false);
    edit:SetFontObject(ChatFontNormal);
    edit:SetWidth(664);
    edit:SetText("");
    edit:SetTextColor(KBP_UnpackColor(KBP_THEME.text));
    edit:SetScript("OnEscapePressed", function(self) self:ClearFocus(); end);
    scroll:SetScrollChild(edit);
    local workBg = workCard:CreateTexture(nil, "BACKGROUND");
    workBg:SetTexture(KBP_BLANK);
    workBg:SetVertexColor(KBP_UnpackColor(KBP_THEME.input));
    workBg:SetPoint("TOPLEFT", workCard, "TOPLEFT", 10, -10);
    workBg:SetPoint("BOTTOMRIGHT", workCard, "BOTTOMRIGHT", -10, 66);

    KBP_CreateButton(workCard, "Export Selected", 126, 30, 14, -364, function()
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile or "";
        local export = KBP_ExportProfile(name);
        if export then
            KBP_SetPreview(export);
            if UI.previewBox then UI.previewBox:HighlightText(0); UI.previewBox:SetFocus(); end
            KBP_Print("Safe export string placed in the Workbench. Press Ctrl+C to copy it.");
        end
    end, "primary");
    KBP_CreateLabel(workCard, "Import as", 154, -371, 58, "GameFontDisableSmall", KBP_THEME.muted);
    UI.importNameBox = KBP_CreateEditBox(workCard, 214, 28, 210, -365);
    KBP_CreateButton(workCard, "Import", 86, 30, 438, -364, function()
        local imported = KBP_ImportProfileString(UI.previewBox and UI.previewBox:GetText() or "", KBP_Trim(UI.importNameBox:GetText()));
        if imported then KBP_SelectProfile(imported); KBP_RefreshProfileList(); end
    end, "success");
    KBP_CreateButton(workCard, "Select All", 86, 30, 534, -364, function()
        if UI.previewBox then UI.previewBox:SetFocus(); UI.previewBox:HighlightText(0); end
    end);
    KBP_CreateButton(workCard, "Clear", 70, 30, 630, -364, function() KBP_SetPreview(""); end, "danger");

    -- Recovery page ---------------------------------------------------------
    local recoveryPage = CreateFrame("Frame", nil, content);
    recoveryPage:SetAllPoints(content);
    UI.pages.recovery = recoveryPage;

    local recoveryHead = KBP_CreatePanel(recoveryPage, 0, 0, 728, 72, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(recoveryHead, "Recovery & safety", 14, -14, 700);
    KBP_CreateLabel(recoveryHead, "Recovery tools do not replace your saved profiles; they provide extra undo paths around destructive operations.", 14, -46, 690, "GameFontHighlightSmall", KBP_THEME.muted);

    local card1, _, body1 = KBP_CreateInfoCard(recoveryPage, "Restore last binding backup", "Restores the automatic binding snapshot created before the last transactional restore.", 0, -86, 352, 116, KBP_THEME.accent);
    KBP_CreateButton(card1, "Restore Binding Backup", 174, 30, 14, -72, function()
        if KBP_RestoreLast() then local name = KBP_SelectedProfile; if name then KBP_SelectProfile(name); end end
    end, "primary");

    local card2, _, body2 = KBP_CreateInfoCard(recoveryPage, "Undo profile revision", "Recovers the latest overwritten, deleted, or renamed revision for the selected profile.", 376, -86, 352, 116, KBP_THEME.success);
    KBP_CreateButton(card2, "Undo Selected Profile", 162, 30, 14, -72, function()
        local name = UI.nameBox and KBP_Trim(UI.nameBox:GetText()) or KBP_SelectedProfile or "";
        local ok, restoredName = KBP_RestoreLatestProfileRevision(name);
        if ok then KBP_SelectProfile(restoredName); KBP_RefreshProfileList(); end
    end, "success");

    local card3, _, body3 = KBP_CreateInfoCard(recoveryPage, "Clear unprotected profiles", "Removes unprotected KBP profiles while keeping current keybindings intact. Clear-backup history is preserved.", 0, -218, 352, 132, KBP_THEME.warning);
    KBP_CreateButton(card3, "Clear Unprotected", 146, 30, 14, -86, function()
        KBP_ClearProfiles();
        KBP_RefreshProfileList();
        KBP_SetPreview("Unprotected profiles cleared. Current keybindings and keybinding restore point were untouched. Clear-backup history was preserved.");
    end, "danger");

    local card4, _, body4 = KBP_CreateInfoCard(recoveryPage, "Restore cleared profiles", "Restores missing profiles from the latest clear backup without overwriting profiles that already exist.", 376, -218, 352, 132, KBP_THEME.accent);
    KBP_CreateButton(card4, "Restore Missing Profiles", 174, 30, 14, -86, function()
        if KBP_RestoreProfileBackup() then KBP_RefreshProfileList(); end
    end, "primary");

    local safetyCard = KBP_CreatePanel(recoveryPage, 0, -366, 728, 150, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(safetyCard, "Safety model", 14, -14, 700);
    KBP_CreateLabel(safetyCard, "1. Target binding set is loaded and snapshotted before changes.", 18, -46, 690, "GameFontHighlightSmall", KBP_THEME.text);
    KBP_CreateLabel(safetyCard, "2. Saved mappings are applied and verified using WotLK-aware readback.", 18, -68, 690, "GameFontHighlightSmall", KBP_THEME.text);
    KBP_CreateLabel(safetyCard, "3. Real application or persistence failures trigger rollback.", 18, -90, 690, "GameFontHighlightSmall", KBP_THEME.text);
    KBP_CreateLabel(safetyCard, "4. Portable imports are parsed as data; imported text is not executed as Lua.", 18, -112, 690, "GameFontHighlightSmall", KBP_THEME.text);

    -- Help / About page -----------------------------------------------------
    local helpPage = CreateFrame("Frame", nil, content);
    helpPage:SetAllPoints(content);
    UI.pages.help = helpPage;

    local aboutCard = KBP_CreatePanel(helpPage, 0, 0, 728, 150, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(aboutCard, "Key Bindings Profiler", 14, -14, 700);
    KBP_CreateLabel(aboutCard, "A standalone WotLK keybinding profile manager focused on exact snapshots, safe restoration, portability, and recovery.", 14, -46, 690, "GameFontHighlightSmall", KBP_THEME.text);
    KBP_CreateLabel(aboutCard, "Original addon: zimeng  |  Original version: 1.2  |  Fork maintainer: Sinus_Iridum", 14, -75, 690, "GameFontHighlightSmall", KBP_THEME.muted);
    KBP_CreateLabel(aboutCard, "Fork version: "..KBP_VERSION.."  |  Client: WotLK 3.3.5a  |  Saved profile schema: "..tostring(PROFILE_SCHEMA), 14, -99, 690, "GameFontHighlightSmall", KBP_THEME.muted);
    KBP_CreateLabel(aboutCard, "GUI: native WoW frames only; no external UI library dependency.", 14, -123, 690, "GameFontHighlightSmall", KBP_THEME.accent);

    local commandsCard = KBP_CreatePanel(helpPage, 0, -164, 728, 352, KBP_THEME.panel, KBP_THEME.borderSoft);
    KBP_CreateSectionTitle(commandsCard, "Quick commands", 14, -14, 700);
    local commands = {
        "/kbp                          Open / close this GUI",
        "/kbp save <profile>           Save current bindings",
        "/kbp restore <profile>        Transactional exact restore",
        "/kbp merge <profile>          Transactional merge restore",
        "/kbp preview <profile>        Print preview summary",
        "/kbp export <profile>         Open Workbench with export string",
        "/kbp protect <profile>        Protect a saved profile",
        "/kbp unlock <profile>         Unlock a protected profile",
        "/kbp restorelast              Restore last binding backup",
        "/kbp undo <profile>           Recover latest profile revision",
        "/kbp target current|account|character",
    };
    for i = 1, #commands do
        KBP_CreateLabel(commandsCard, commands[i], 18, -43 - ((i - 1) * 25), 690, "GameFontHighlightSmall", i % 2 == 1 and KBP_THEME.text or KBP_THEME.muted);
    end
    KBP_CreateButton(helpPage, "Print Full Help to Chat", 170, 30, 0, -486, function() KBP_Usage(); end, "primary");

    KBP_ShowPage("profiles");
    return f;
end
local function KBP_ToggleGUI()
    local f = KBP_CreateGUI();
    if f:IsShown() then f:Hide(); else f:Show(); KBP_RefreshProfileList(); KBP_SelectProfile(KBP_SelectedProfile); end
end

function SlashCmdList.KBP(msg, editbox)
    KBP_EnsureDB();
    msg = KBP_Trim(msg or "");
    if msg == "" then KBP_ToggleGUI(); return; end
    local argv = KBP_SplitArgs(msg);
    local cmd = string.lower(argv[1] or "");

    if cmd == "gui" or cmd == "show" then
        KBP_ToggleGUI();
    elseif cmd == "save" and argv[2] then
        KBP_SaveProfile(argv[2]);
    elseif (cmd == "restore" or cmd == "load") and argv[2] then
        KBP_ApplyProfile(argv[2], true, KBP_BindingTarget);
    elseif cmd == "merge" and argv[2] then
        KBP_ApplyProfile(argv[2], false, KBP_BindingTarget);
    elseif cmd == "preview" and argv[2] then
        local text = KBP_BuildPreview(argv[2], true, KBP_BindingTarget);
        local lineCount = 0;
        for line in string.gmatch(text, "[^\n]+") do
            print(line); lineCount = lineCount + 1;
            if lineCount > 35 then print("Preview truncated in chat. Open /kbp for the full preview box."); break; end
        end
        KBP_SetPreview(text);
    elseif cmd == "export" and argv[2] then
        local export = KBP_ExportProfile(argv[2]);
        if export then
            local f = KBP_CreateGUI();
            f:Show();
            KBP_RefreshProfileList();
            KBP_ShowPage("workbench");
            KBP_SetPreview(export);
            if UI and UI.previewBox then UI.previewBox:SetFocus(); UI.previewBox:HighlightText(0); end
        end
    elseif cmd == "protect" and argv[2] then
        if KBP_SetProfileProtected(argv[2], true) then KBP_SelectProfile(KBP_ResolveProfileName(argv[2])); end
    elseif cmd == "unlock" and argv[2] then
        if KBP_SetProfileProtected(argv[2], false) then KBP_SelectProfile(KBP_ResolveProfileName(argv[2])); end
    elseif cmd == "filter" then
        KBP_ProfileFilter = KBP_Trim(string.sub(msg, 7));
        if UI and UI.filterBox then UI.filterBox:SetText(KBP_ProfileFilter); end
        KBP_ListOffset = 0; KBP_RefreshProfileList();
    elseif cmd == "restorelast" or cmd == "undo-bindings" then
        KBP_RestoreLast();
    elseif cmd == "undo" and argv[2] then
        local ok, restoredName = KBP_RestoreLatestProfileRevision(argv[2]); if ok then KBP_SelectProfile(restoredName); end
    elseif cmd == "copy" and argv[2] and argv[3] then
        KBP_CopyProfile(argv[2], argv[3]);
    elseif cmd == "rename" and argv[2] and argv[3] then
        KBP_RenameProfile(argv[2], argv[3]);
    elseif cmd == "delete" and argv[2] then
        KBP_DeleteProfile(argv[2]);
    elseif cmd == "list" then
        KBP_ListProfiles();
    elseif cmd == "clear" then
        KBP_ClearProfiles();
    elseif cmd == "restoreprofiles" then
        KBP_RestoreProfileBackup();
    elseif cmd == "target" and argv[2] then
        local t = string.lower(argv[2]);
        if t == "current" or t == "account" or t == "character" then
            KBP_BindingTarget = t;
            KBP_Print("Binding target set to "..KBP_GetTargetLabel()..".");
            KBP_UpdateBindingTargetButton();
        else
            KBP_Print("Target must be current, account, or character.", 1, 0.2, 0.2);
        end
    else
        KBP_Usage();
    end
    KBP_RefreshProfileList();
end

local frame = CreateFrame("Frame");
frame:RegisterEvent("ADDON_LOADED");
frame:SetScript("OnEvent", function(self, event, arg1)
    if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
        KBP_RecordLoaded();
        KBP_Print("Loaded v"..KBP_VERSION..". Type /kbp for the GUI.");
    end
end);
