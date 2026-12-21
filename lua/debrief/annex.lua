---Annex (`also`) location logic for one step: the main file plus its
---folded companion entries, addressed by subindex (0 = main, 1..N entries
---in order). Pure helpers over a step and its missing sets; the HUD owns
---the current subindex state and every window/extmark concern.
local M = {}

---Annex entries of `step` (empty when the step carries none).
---@param step DebriefStep|nil
---@return DebriefAlso[]
function M.entries(step)
  if not step then
    return {}
  end
  return step.also or {}
end

---Location count of `step`: main file plus annex entries.
---@param step DebriefStep|nil
---@return integer
function M.count(step)
  return #M.entries(step) + 1
end

---`sub` clamped to a valid location index of `step` (0..entry count).
---@param step DebriefStep|nil
---@param sub any
---@return integer
function M.clamp(step, sub)
  local n = math.floor(tonumber(sub) or 0)
  return math.max(0, math.min(n, #M.entries(step)))
end

---Location at `sub`: the annex entry when past the main file, else the
---step itself; nil when there is no step or no such entry.
---@param step DebriefStep|nil
---@param sub integer
---@return DebriefStep|DebriefAlso|nil
function M.at(step, sub)
  if not step then
    return nil
  end
  if sub > 0 then
    local entry = M.entries(step)[sub]
    if entry then
      return entry
    end
  end
  return step
end

---Subindices a cycle may land on, in order: every non-deleted location
---whose file is present (`main_missing`/`also_missing` name the gone ones
---for this step; `also_missing` maps subindex -> true).
---@param step DebriefStep
---@param main_missing boolean
---@param also_missing? table<number, boolean>
---@return integer[]
function M.live(step, main_missing, also_missing)
  local subs = {}
  if step.kind ~= "deleted" and not main_missing then
    subs[#subs + 1] = 0
  end
  for sub, entry in ipairs(M.entries(step)) do
    if entry.kind ~= "deleted" and not (also_missing and also_missing[sub]) then
      subs[#subs + 1] = sub
    end
  end
  return subs
end

---Subindex `count` landings from `subindex` along `live(step, ...)`,
---wrapping at both ends, computed directly from the landing position —
---never by stepping one landing at a time, so a huge count stays O(1)
---after the live list is built. Nil when no location can land.
---@param step DebriefStep
---@param subindex integer current subindex (may itself be unlandable)
---@param direction integer 1 forward, -1 back
---@param count? number landings to move
---@param main_missing boolean
---@param also_missing? table<number, boolean>
---@return integer|nil
function M.cycle(step, subindex, direction, count, main_missing, also_missing)
  local subs = M.live(step, main_missing, also_missing)
  if #subs == 0 then
    return nil
  end
  local n = math.max(1, math.floor(tonumber(count) or 1))
  local start
  if direction > 0 then
    -- First landing past the origin, wrapping to the main file.
    start = #subs + 1
    for i, sub in ipairs(subs) do
      if sub > subindex and start > #subs then
        start = i
      end
    end
    if start > #subs then
      start = 1
    end
    local target = (start - 1 + (n - 1)) % #subs + 1
    return subs[target]
  end
  -- Last landing before the origin, wrapping to the final entry.
  start = #subs + 1
  for i = #subs, 1, -1 do
    if subs[i] < subindex and start > #subs then
      start = i
    end
  end
  if start > #subs then
    start = #subs
  end
  local target = (start - 1 - (n - 1)) % #subs + 1
  return subs[target]
end

---Whether two missing-also sets name the same annex entries.
---@param a table<number, table<number, boolean>>
---@param b table<number, table<number, boolean>>
---@return boolean
function M.same_missing(a, b)
  for i, subs in pairs(a) do
    for j in pairs(subs) do
      if not (b[i] and b[i][j]) then
        return false
      end
    end
  end
  for i, subs in pairs(b) do
    for j in pairs(subs) do
      if not (a[i] and a[i][j]) then
        return false
      end
    end
  end
  return true
end

return M
