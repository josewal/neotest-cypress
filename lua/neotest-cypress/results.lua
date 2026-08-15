local vim = vim
local util = require("neotest-cypress.util")
local lib = require("neotest.lib")

local M = {}

-- Map Cypress test state to NeoTest status
local function map_status(cypress_state)
  local mapped_status =
  (cypress_state == "passed" and "passed") or
  (cypress_state == "failed" and "failed") or
  ((cypress_state == "pending" or cypress_state == "skipped") and "skipped") or
  "skipped"

  util.log({
    cypress_state = cypress_state,
    mapped_status = mapped_status
  }, "DEBUG")

  return mapped_status
end

-- Extract error information from Cypress test result
local function extract_errors(test)
  return util.safe_call(function()
    if not test.err or test.err == vim.NIL then
      util.log("No error information found", "DEBUG")
      return nil
    end

    local errors = {}
    local err = test.err

    -- Build error message
    local message = err.message or "Test failed"

    if err.stack then
      table.insert(errors, {
        message = message .. "\n" .. err.stack,
      })
    else
      table.insert(errors, {
        message = message,
      })
    end

    util.log({
      message = message,
      has_stack = not not err.stack
    }, "DEBUG")

    return errors
  end)
end



-- Extract JSON from Cypress output (may have other text mixed in)
local function extract_json_from_output(output)
  -- If the output looks like pure JSON (starts with {), try to use it directly
  local trimmed = output:match("^%s*(.-)%s*$") -- trim whitespace
  if trimmed:sub(1, 1) == "{" then
    -- Try to validate it's complete JSON by checking if it ends with }
    if trimmed:sub(-1) == "}" then
      util.log("Using output as pure JSON", "DEBUG")
      return trimmed
    end
  end

  -- Cypress JSON reporter outputs JSON to stdout, but there may be other output mixed in
  -- Look for the JSON object that starts with { and contains "stats" or "runs"
  
  -- Try multiple patterns for finding JSON start
  local patterns = {
    '{"stats":',      -- Direct stats object (JSON reporter)
    '{"runs":',       -- Full run results
    '{%s*"stats"',    -- Stats with whitespace
    '{%s*"runs"',     -- Runs with whitespace
    '{"[^"]*":[^{]*{' -- Any JSON object that might contain nested objects
  }

  local json_start = nil
  for _, pattern in ipairs(patterns) do
    json_start = output:find(pattern)
    if json_start then
      util.log("Found JSON start with pattern: " .. pattern, "DEBUG")
      break
    end
  end

  if not json_start then
    -- Last resort: look for any object that starts with { and has reasonable content
    for i = 1, #output do
      if output:sub(i, i) == '{' then
        -- Check if this looks like a reasonable JSON start (has quotes and colons nearby)
        local sample = output:sub(i, math.min(i + 50, #output))
        if sample:find('":') then
          json_start = i
          util.log("Found JSON start at position " .. i, "DEBUG")
          break
        end
      end
    end
  end

  if not json_start then
    util.log("Could not find JSON start in output", "WARN")
    util.log("Output preview: " .. output:sub(1, 200), "DEBUG")
    return nil
  end

  -- Find the matching closing brace, respecting string literals
  local depth = 0
  local json_end = nil
  local in_string = false
  local escape_next = false

  for i = json_start, #output do
    local char = output:sub(i, i)

    if escape_next then
      -- Skip this character since it was escaped (e.g., \")
      escape_next = false
    elseif char == '\\' and in_string then
      -- Next character is escaped
      escape_next = true
    elseif char == '"' then
      -- Toggle string state
      in_string = not in_string
    elseif not in_string then
      -- Only count braces if we are NOT inside a string literal
      if char == '{' then
        depth = depth + 1
      elseif char == '}' then
        depth = depth - 1
        if depth == 0 then
          json_end = i
          break
        end
      end
    end
  end

  if not json_end then
    util.log("Could not find JSON end in output (depth=" .. depth .. ")", "WARN")
    util.log("Output from json_start: " .. output:sub(json_start, json_start + 200), "DEBUG")
    return nil
  end

  local json_str = output:sub(json_start, json_end)
  util.log("Extracted JSON length: " .. #json_str, "DEBUG")
  return json_str
end

-- Build a map of fullTitle to position ID by walking the tree
local function build_position_map(tree)
  local map = {}
  
  -- iter_nodes() returns an iterator that yields (index, node) pairs
  for _, node in tree:iter_nodes() do
    local data = node:data()
    
    -- Build the fullTitle from the position ID
    -- Position ID format: file_path::describe::test
    -- We need to extract everything after file_path and join with spaces
    if data.type == "test" then
      local parts = vim.split(data.id, "::", { plain = true })
      -- Skip the first part (file path) and join the rest with spaces
      local fullTitle = table.concat(vim.list_slice(parts, 2), " ")
      map[fullTitle] = data.id
      
      util.log({
        fullTitle = fullTitle,
        pos_id = data.id
      }, "DEBUG")
    end
  end
  
  return map
end

-- Parse JSON data and convert to NeoTest results format
local function parse_json_data(data, file_path, tree)
  local results = {}

  -- Cypress JSON reporter structure: { stats: {...}, tests: [...], passes: [...], failures: [...], pending: [...] }
  -- Note: This is different from the full Cypress run output which has { runs: [...] }

  -- Build a map of fullTitle -> state from the passes/failures/pending arrays
  local state_map = {}
  
  if data.passes then
    for _, test in ipairs(data.passes) do
      state_map[test.fullTitle or test.title] = "passed"
    end
  end
  
  if data.failures then
    for _, test in ipairs(data.failures) do
      state_map[test.fullTitle or test.title] = "failed"
    end
  end
  
  if data.pending then
    for _, test in ipairs(data.pending) do
      state_map[test.fullTitle or test.title] = "skipped"
    end
  end

  local tests = data.tests

  -- If data has 'runs' structure (full Cypress output), extract tests from there
  if not tests and data.runs and #data.runs > 0 then
    local run = data.runs[1]
    tests = run.tests
  end

  if not tests then
    util.log("No tests found in JSON data", "WARN")
    util.log({ data_keys = vim.tbl_keys(data) }, "DEBUG")
    return results
  end

  -- Build map of fullTitle -> position ID from the tree
  local position_map = tree and build_position_map(tree) or {}

  -- Process each test result
  for _, test in ipairs(tests) do
    -- Cypress JSON reporter gives us:
    -- - title: just the test name
    -- - fullTitle: complete path with describe blocks separated by spaces
    -- We need to map this to the position IDs that discover_positions created
    
    local fullTitle = test.fullTitle or test.title
    
    -- Try to find the position ID from the tree
    local pos_id = position_map[fullTitle]
    
    -- Fallback to old behavior if tree not provided or position not found
    if not pos_id then
      pos_id = file_path .. "::" .. fullTitle
      util.log({
        message = "Position not found in tree, using fallback",
        fullTitle = fullTitle,
        fallback_pos_id = pos_id
      }, "WARN")
    end
    
    -- Get state from the state_map, or use test.state if available, or default to skipped
    local cypress_state = state_map[fullTitle] or test.state or "skipped"
    local status = map_status(cypress_state)
    local errors = nil

    if status == "failed" then
      errors = extract_errors(test)
    end

    results[pos_id] = {
      status = status,
      errors = errors,
      short = test.err and test.err.message or nil,
    }
    
    util.log({
      test_title = test.title,
      test_fullTitle = fullTitle,
      pos_id = pos_id,
      cypress_state = cypress_state,
      status = status
    }, "DEBUG")
  end

  util.log({
    total_results = #tests,
    processed_results = vim.tbl_count(results)
  }, "INFO")

  return results
end

-- Parse Cypress JSON output from stdout content
function M.parse_from_output(output_content, file_path, tree)
  return util.safe_call(function()
    util.log({
      output_length = #output_content,
      file_path = file_path
    }, "DEBUG")

    -- Extract JSON from the output (may contain non-JSON text)
    local json_str = extract_json_from_output(output_content)

    if not json_str then
      util.log("Failed to extract JSON from output", "ERROR")
      util.log({ output_preview = output_content:sub(1, 500) }, "DEBUG")
      return {}
    end

    local success, data = pcall(vim.json.decode, json_str)
    if not success then
      util.log("Failed to parse JSON: " .. tostring(data), "ERROR")
      util.log({ json_preview = json_str }, "DEBUG")
      return {}
    end

    return parse_json_data(data, file_path, tree)
  end)
end

-- Parse Cypress JSON output from file (legacy, kept for compatibility)
function M.parse(results_path, file_path, tree)
  return util.safe_call(function()
    util.log({
      results_path = results_path,
      file_path = file_path
    }, "DEBUG")

    -- Check if file exists
    local file_exists = lib.files.exists(results_path)
    if not file_exists then
      util.log("Results file does not exist: " .. results_path, "ERROR")
      return {}
    end

    local content = lib.files.read(results_path)
    return M.parse_from_output(content, file_path, tree)
  end)
end

return M
