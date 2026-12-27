local M = {}

--- Decode one line of tryke output, or return nil when it is not a JSON
--- object. A stray print can land between events, and `42` and `null` are
--- valid JSON too. Nulls inside the object become nil.
---@param line string
---@return table|nil
function M.decode_object(line)
  local ok, decoded = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

return M
