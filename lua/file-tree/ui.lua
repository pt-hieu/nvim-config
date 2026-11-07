local Popup = require('nui.popup')
local Layout = require('nui.layout')
local Input = require('nui.input')
local Menu = require('nui.menu')
local state = require('file-tree.state')
local tree_mod = require('file-tree.tree')
local icons = require('file-tree.icons')
local fs = require('file-tree.fs')
local filter = require('file-tree.filter')
local git = require('file-tree.git')

local M = {}

-- Debounce timer for preview panel
local preview_timer = nil
local PREVIEW_DEBOUNCE_MS = 300

-- Debounce timer for re-rendering while typing in the filter
local filter_timer = nil
local FILTER_DEBOUNCE_MS = 60

-- Preview limits: file previews read at most this many bytes and lines.
local PREVIEW_MAX_BYTES = 64 * 1024
local PREVIEW_MAX_LINES = 200

-- Bumped per git status request so superseded results can be dropped.
local git_request_id = 0

-- Layout: tree takes a quarter of the row, but never so little that deeply
-- nested names get truncated, so it is floored at MIN_TREE_WIDTH columns.
local LAYOUT_WIDTH_RATIO = 0.9
local LAYOUT_HEIGHT_RATIO = 0.8
local TREE_WIDTH_RATIO = 0.25
local MIN_TREE_WIDTH = 30

-- Module-level namespaces (created once, reused across renders)
local ns_tree = vim.api.nvim_create_namespace('file-tree')
local ns_cursor = vim.api.nvim_create_namespace('file-tree-cursor')
local ns_preview = vim.api.nvim_create_namespace('file-tree-preview')

-- Every tree row is "<guides><icon> <name>".
local INDENT_GUIDE = '│ '
local NAME_GAP = ' '

-- Byte length, not display width: extmark columns are byte offsets.
local INDENT_GUIDE_BYTES = #INDENT_GUIDE

-- Empty columns between the git indicator and the right edge of the window.
local GIT_INDICATOR_MARGIN = '   '

local function row_prefix(icon, depth)
	return string.rep(INDENT_GUIDE, depth) .. icon .. NAME_GAP
end

local function debounced_preview()
	if preview_timer then
		vim.fn.timer_stop(preview_timer)
	end
	preview_timer = vim.fn.timer_start(PREVIEW_DEBOUNCE_MS, function()
		vim.schedule(function()
			M.preview_current()
		end)
	end)
end

local function cancel_filter_timer()
	if filter_timer then
		vim.fn.timer_stop(filter_timer)
		filter_timer = nil
	end
end

local function debounced_filter()
	cancel_filter_timer()
	filter_timer = vim.fn.timer_start(FILTER_DEBOUNCE_MS, function()
		filter_timer = nil
		-- Schedule to avoid E565 error during text input
		vim.schedule(function()
			if state.state.tree_buf and vim.api.nvim_buf_is_valid(state.state.tree_buf) then
				M.apply_filter()
			end
		end)
	end)
end

-- Custom UI components with Aura purple border

function M.show_select(items, opts, callback)
	local menu_items = {}
	for _, item in ipairs(items) do
		table.insert(menu_items, Menu.item(item))
	end

	local menu = Menu({
		position = '50%',
		size = {
			width = 30,
			height = #items,
		},
		border = {
			style = 'rounded',
			text = {
				top = opts.prompt and (' ' .. opts.prompt .. ' ') or '',
				top_align = 'center',
			},
			padding = { 0, 1 },
		},
		win_options = {
			winhighlight = 'Normal:Normal,FloatBorder:FileTreeBorder',
		},
	}, {
		lines = menu_items,
		keymap = {
			focus_next = { 'j', '<Down>' },
			focus_prev = { 'k', '<Up>' },
			close = { '<Esc>', 'q' },
			submit = { '<CR>' },
		},
		on_submit = function(item)
			callback(item.text)
		end,
		on_close = function()
			callback(nil)
		end,
	})

	menu:mount()
end

function M.show_input(opts, callback)
	local input = Input({
		position = '50%',
		size = {
			width = 40,
		},
		border = {
			style = 'rounded',
			text = {
				top = opts.prompt and (' ' .. opts.prompt .. ' ') or '',
				top_align = 'center',
			},
			padding = { 0, 1 },
		},
		win_options = {
			winhighlight = 'Normal:Normal,FloatBorder:FileTreeBorder',
		},
	}, {
		prompt = '',
		default_value = opts.default or '',
		on_submit = function(value)
			callback(value)
		end,
		on_close = function()
			callback(nil)
		end,
	})

	input:mount()

	-- unmount fires on_close, which calls back
	input:map('n', '<Esc>', function()
		input:unmount()
	end, { noremap = true })
end

function M.show_inline_input(opts, callback)
	local depth = opts.depth or 0
	local parent_idx = opts.parent_idx or state.state.current_idx

	-- Find position at end of folder's children
	local last_child_idx = tree_mod.get_last_child_index(state.state.visible_lines, parent_idx)

	-- Insert placeholder line in tree buffer to make space for input
	local tree_buf = state.state.tree_buf
	local tree_win = state.state.tree_popup.winid
	vim.bo[tree_buf].modifiable = true
	vim.api.nvim_buf_set_lines(tree_buf, last_child_idx, last_child_idx, false, { '' })
	vim.bo[tree_buf].modifiable = false

	-- Park the tree cursor on the placeholder so Neovim scrolls it into view.
	-- Without this the topline read below is stale, and a placeholder deep in a
	-- long tree puts the input off-screen.
	local placeholder_lnum = last_child_idx + 1
	vim.api.nvim_win_set_cursor(tree_win, { placeholder_lnum, 0 })

	-- Calculate position relative to tree popup window
	local tree_pos = vim.api.nvim_win_get_position(tree_win)
	local tree_width = vim.api.nvim_win_get_width(tree_win)
	local topline = vim.fn.line('w0', tree_win)

	-- Row: screen row of the placeholder, offset by how far the tree is scrolled
	local row = tree_pos[1] + (placeholder_lnum - topline)

	-- Span the whole pane so the input background reads as a full-width row,
	-- like the selected row does. The indent lives in the prompt instead.
	local col = tree_pos[2]
	local input_width = tree_width

	-- Exactly the prefix render_tree emits, so the typed name aligns with siblings
	local icon = opts.is_directory and icons.folder_closed or icons.file_default
	local prompt = row_prefix(icon, depth)
	local guides_bytes = depth * INDENT_GUIDE_BYTES

	-- Cleanup runs once, and only deletes the line while it is still our blank
	-- placeholder. Input:unmount fires on_close on top of any explicit call, and
	-- the async git-status render can rewrite the whole buffer meanwhile.
	local cleaned = false
	local function cleanup()
		if cleaned then
			return
		end
		cleaned = true

		if not vim.api.nvim_buf_is_valid(tree_buf) then
			return
		end

		local placeholder = vim.api.nvim_buf_get_lines(tree_buf, last_child_idx, last_child_idx + 1, false)[1]
		if placeholder == '' then
			vim.bo[tree_buf].modifiable = true
			vim.api.nvim_buf_set_lines(tree_buf, last_child_idx, last_child_idx + 1, false, {})
			vim.bo[tree_buf].modifiable = false
		end

		if state.state.tree_popup then
			M.sync_cursor_position()
		end
	end

	local input = Input({
		relative = 'editor',
		position = { row = row, col = col },
		size = { width = input_width },
		border = 'none',
		win_options = {
			winhighlight = 'Normal:FileTreeInput',
		},
	}, {
		prompt = prompt,
		default_value = opts.default or '',
		on_submit = function(value)
			cleanup()
			callback(value)
		end,
		on_close = function()
			cleanup()
			callback(nil)
		end,
	})

	input:mount()

	-- Colour the prompt to match the tree: dim guides, accented icon. Done with
	-- extmarks because a NuiText prompt can only carry one highlight group.
	vim.api.nvim_buf_set_extmark(input.bufnr, ns_tree, 0, 0, {
		end_col = guides_bytes,
		hl_group = 'FileTreeIndent',
	})
	vim.api.nvim_buf_set_extmark(input.bufnr, ns_tree, 0, guides_bytes, {
		end_col = guides_bytes + #icon,
		hl_group = 'FileTreeInputIcon',
	})

	-- unmount fires on_close, which cleans up and calls back
	input:map('n', '<Esc>', function()
		input:unmount()
	end, { noremap = true })
end

function M.create_and_show()
	local root_name = fs.get_name(state.state.root)

	-- Create tree popup (left pane)
	state.state.tree_popup = Popup({
		enter = true,
		focusable = true,
		border = {
			style = 'rounded',
			text = {
				top = '  ' .. root_name .. ' ',
				top_align = 'center',
			},
		},
	})

	-- Create preview popup (right pane)
	state.state.preview_popup = Popup({
		focusable = true,
		border = {
			style = 'rounded',
			text = {
				top = ' Preview ',
				top_align = 'center',
			},
		},
		win_options = {
			wrap = true,
		},
	})

	-- Create layout (1:4 tree to preview, tree floored at MIN_TREE_WIDTH)
	local layout_width = math.floor(vim.o.columns * LAYOUT_WIDTH_RATIO)
	local tree_width = math.max(MIN_TREE_WIDTH, math.floor(layout_width * TREE_WIDTH_RATIO))
	tree_width = math.min(tree_width, layout_width - 1)
	local preview_width = layout_width - tree_width

	state.state.layout = Layout(
		{
			position = '50%',
			size = {
				width = layout_width,
				height = math.floor(vim.o.lines * LAYOUT_HEIGHT_RATIO),
			},
		},
		Layout.Box({
			Layout.Box(state.state.tree_popup, { size = { width = tree_width } }),
			Layout.Box(state.state.preview_popup, { size = { width = preview_width } }),
		}, { dir = 'row' })
	)

	-- Mount layout
	state.state.layout:mount()

	-- Store buffer references
	state.state.tree_buf = state.state.tree_popup.bufnr
	state.state.preview_buf = state.state.preview_popup.bufnr

	-- Set buffer options
	vim.bo[state.state.tree_buf].modifiable = false
	vim.bo[state.state.tree_buf].buftype = 'nofile'
	vim.bo[state.state.preview_buf].modifiable = false
	vim.bo[state.state.preview_buf].buftype = 'nofile'

	-- Set up keymaps
	M.setup_keymaps()

	-- Render tree; the caller previews once the selection is final
	M.render_tree()
end

function M.setup_keymaps()
	local opts = { noremap = true, silent = true }

	-- Tree pane keymaps
	state.state.tree_popup:map('n', 'j', function()
		M.move_cursor(1)
	end, opts)

	state.state.tree_popup:map('n', 'k', function()
		M.move_cursor(-1)
	end, opts)

	state.state.tree_popup:map('n', 'l', function()
		M.action_expand_or_open()
	end, opts)

	state.state.tree_popup:map('n', 'h', function()
		M.action_collapse_or_parent()
	end, opts)

	state.state.tree_popup:map('n', '<CR>', function()
		M.action_open_and_close()
	end, opts)

	state.state.tree_popup:map('n', '{', function()
		M.jump_to_parent()
	end, opts)

	state.state.tree_popup:map('n', '}', function()
		M.jump_to_parent_sibling()
	end, opts)

	state.state.tree_popup:map('n', '<Tab>', function()
		vim.api.nvim_set_current_win(state.state.preview_popup.winid)
	end, opts)

	state.state.tree_popup:map('n', 'q', function()
		M.close()
	end, opts)

	state.state.tree_popup:map('n', '<Esc>', function()
		M.close()
	end, opts)

	-- CRUD keymaps
	state.state.tree_popup:map('n', 'a', function()
		M.action_create(false)
	end, opts)

	state.state.tree_popup:map('n', 'A', function()
		M.action_create(true)
	end, opts)

	state.state.tree_popup:map('n', 'r', function()
		M.action_rename()
	end, opts)

	state.state.tree_popup:map('n', 'd', function()
		M.action_delete()
	end, opts)

	-- Filter keymap
	state.state.tree_popup:map('n', '/', function()
		M.enter_filter_mode()
	end, opts)

	-- Jump to the next/previous row starting with a typed character
	state.state.tree_popup:map('n', 'f', function()
		M.find_char(1)
	end, opts)

	state.state.tree_popup:map('n', 'F', function()
		M.find_char(-1)
	end, opts)

	state.state.tree_popup:map('n', ';', function()
		M.repeat_find(false)
	end, opts)

	state.state.tree_popup:map('n', ',', function()
		M.repeat_find(true)
	end, opts)

	-- Grep in path keymap
	state.state.tree_popup:map('n', 'g', function()
		M.action_grep_in_path()
	end, opts)

	-- Preview pane keymaps
	state.state.preview_popup:map('n', '<Tab>', function()
		vim.api.nvim_set_current_win(state.state.tree_popup.winid)
	end, opts)

	state.state.preview_popup:map('n', 'q', function()
		M.close()
	end, opts)

	state.state.preview_popup:map('n', '<Esc>', function()
		M.close()
	end, opts)
end

function M.render_tree()
	-- Flatten visible lines
	local all_lines = tree_mod.flatten_visible(state.state.tree, state.state.expanded_paths)

	-- Apply filter if active
	if state.state.filter_text ~= '' then
		state.state.visible_lines = filter.filter_tree(all_lines, state.state.filter_text)
	else
		state.state.visible_lines = all_lines
	end

	-- A filter can leave fewer rows than the selection index
	state.state.current_idx = math.max(math.min(state.state.current_idx, #state.state.visible_lines), 1)

	local lines = {}
	local highlights = {}

	for i, node in ipairs(state.state.visible_lines) do
		local line_idx = i - 1
		local is_expanded = state.is_expanded(node.path)
		local icon, icon_hl = icons.get_icon(node.name, node.type, is_expanded)
		local is_ignored = git.is_ignored(node.path, state.state.git_ignored)
		if is_ignored then
			icon_hl = 'FileTreeGitIgnored'
		end

		-- Build content (indent + icon + name)
		local line = row_prefix(icon, node.depth) .. node.name

		-- Git status indicator (drawn right-aligned as virtual text)
		local git_status = state.state.git_status[node.path]
		local git_icon, git_hl = icons.get_git_indicator(git_status)

		table.insert(lines, line)

		-- Highlight each indent guide
		for d = 0, node.depth - 1 do
			local col_start = d * INDENT_GUIDE_BYTES
			table.insert(highlights, {
				line = line_idx,
				col_start = col_start,
				col_end = col_start + INDENT_GUIDE_BYTES,
				hl_group = 'FileTreeIndent',
			})
		end

		-- Highlight icon
		local icon_start = node.depth * INDENT_GUIDE_BYTES
		local icon_end = icon_start + #icon
		table.insert(highlights, {
			line = line_idx,
			col_start = icon_start,
			col_end = icon_end,
			hl_group = icon_hl,
		})

		-- Highlight name
		local name_start = icon_end + 1
		local name_end = name_start + #node.name
		local name_hl = node.type == 'directory' and 'FileTreeFolder' or 'FileTreeFile'
		if is_ignored then
			name_hl = 'FileTreeGitIgnored'
		end
		if node.is_root then
			name_hl = 'FileTreeRootName'
		end
		table.insert(highlights, {
			line = line_idx,
			col_start = name_start,
			col_end = name_end,
			hl_group = name_hl,
		})

		-- Git indicator, kept clear of the right edge
		if git_icon and git_hl then
			table.insert(highlights, {
				line = line_idx,
				col_start = #line,
				virt_text = { { git_icon, git_hl }, { GIT_INDICATOR_MARGIN } },
			})
		end
	end

	-- Update buffer
	vim.bo[state.state.tree_buf].modifiable = true
	vim.api.nvim_buf_set_lines(state.state.tree_buf, 0, -1, false, lines)
	vim.bo[state.state.tree_buf].modifiable = false

	-- Apply highlights
	vim.api.nvim_buf_clear_namespace(state.state.tree_buf, ns_tree, 0, -1)
	for _, hl in ipairs(highlights) do
		if hl.virt_text then
			vim.api.nvim_buf_set_extmark(state.state.tree_buf, ns_tree, hl.line, hl.col_start, {
				virt_text = hl.virt_text,
				virt_text_pos = 'right_align',
			})
		else
			vim.api.nvim_buf_set_extmark(state.state.tree_buf, ns_tree, hl.line, hl.col_start, {
				end_col = hl.col_end,
				hl_group = hl.hl_group,
			})
		end
	end

	-- Update cursor highlight
	M.update_cursor_highlight()

	-- Sync cursor position
	M.sync_cursor_position()
end

function M.move_cursor(direction)
	if state.move_selection(direction) then
		M.update_cursor_highlight()
		M.sync_cursor_position()
		debounced_preview()
	end
end

function M.sync_cursor_position()
	local win = state.state.tree_popup.winid
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_win_set_cursor(win, { state.state.current_idx, 0 })
	end
end

function M.update_cursor_highlight()
	vim.api.nvim_buf_clear_namespace(state.state.tree_buf, ns_cursor, 0, -1)

	local line = state.state.current_idx - 1
	vim.api.nvim_buf_set_extmark(state.state.tree_buf, ns_cursor, line, 0, {
		line_hl_group = 'FileTreeSelection',
	})
end

function M.action_expand_or_open()
	local node = state.get_current_node()
	if not node then
		return
	end

	if node.type == 'directory' then
		-- Expand directory
		state.set_expanded(node.path, true)
		M.render_tree()
	else
		-- Open file
		M.open_file(node.path)
	end
end

function M.action_collapse_or_parent()
	local node = state.get_current_node()
	if not node then
		return
	end

	if node.type == 'directory' and state.is_expanded(node.path) then
		-- Collapse directory
		state.set_expanded(node.path, false)
		M.render_tree()
	else
		-- Go to parent
		M.jump_to_parent()
	end
end

function M.action_open_and_close()
	local node = state.get_current_node()
	if not node then
		return
	end

	if node.type == 'file' then
		M.open_file(node.path)
		M.close()
	else
		-- Toggle directory
		state.toggle_expanded(node.path)
		M.render_tree()
	end
end

-- Selects row `idx`, if any, and refreshes the cursor and preview
local function jump_to_index(idx)
	if idx then
		state.set_selection(idx)
		M.update_cursor_highlight()
		M.sync_cursor_position()
		debounced_preview()
	end
end

function M.jump_to_parent()
	jump_to_index(tree_mod.find_parent_index(state.state.visible_lines, state.state.current_idx))
end

function M.jump_to_parent_sibling()
	jump_to_index(tree_mod.find_parent_sibling_index(state.state.visible_lines, state.state.current_idx))
end

-- The last f/F search, so ; and , can repeat it
local last_find = nil

local function jump_to_initial(char, direction)
	jump_to_index(tree_mod.find_by_initial(state.state.visible_lines, state.state.current_idx, char, direction))
end

function M.find_char(direction)
	local ok, char = pcall(vim.fn.getcharstr)
	-- <Esc> (or an interrupt) cancels, as with Vim's f
	if not ok or char == '\27' then
		return
	end

	last_find = { char = char, direction = direction }
	jump_to_initial(char, direction)
end

function M.repeat_find(reverse)
	if not last_find then
		return
	end

	jump_to_initial(last_find.char, reverse and -last_find.direction or last_find.direction)
end

function M.open_file(path)
	M.close()
	vim.cmd('edit ' .. vim.fn.fnameescape(path))
end

function M.preview_current()
	local node = state.get_current_node()
	if not node then
		return
	end

	if node.type == 'directory' then
		-- Show directory info
		state.state.preview_popup.border:set_text('top', '  ' .. node.name .. '/ ', 'center')
		vim.wo[state.state.preview_popup.winid].number = false

		local children_nodes = {}
		local children = {}
		if node.children then
			children_nodes = node.children
		else
			-- Load children for preview
			tree_mod.load_children(node)
			if node.children then
				children_nodes = node.children
			end
		end

		-- Only as many entries as the window can show
		local max_entries = math.max(vim.api.nvim_win_get_height(state.state.preview_popup.winid), 1)
		if #children_nodes > max_entries then
			children_nodes = vim.list_slice(children_nodes, 1, max_entries)
		end

		for _, child in ipairs(children_nodes) do
			local icon, _ = icons.get_icon(child.name, child.type, false)
			table.insert(children, icon .. ' ' .. child.name)
		end

		if #children == 0 then
			children = { '(empty directory)' }
		end

		vim.bo[state.state.preview_buf].modifiable = true
		vim.api.nvim_buf_set_lines(state.state.preview_buf, 0, -1, false, children)
		vim.bo[state.state.preview_buf].modifiable = false
		vim.bo[state.state.preview_buf].filetype = ''

		-- Apply highlights to folder preview
		vim.api.nvim_buf_clear_namespace(state.state.preview_buf, ns_preview, 0, -1)
		for i, child in ipairs(children_nodes) do
			local icon, icon_hl = icons.get_icon(child.name, child.type, false)
			local name_hl = child.type == 'directory' and 'FileTreeFolder' or 'FileTreeFile'
			if git.is_ignored(child.path, state.state.git_ignored) then
				icon_hl = 'FileTreeGitIgnored'
				name_hl = 'FileTreeGitIgnored'
			end
			-- Highlight icon
			vim.api.nvim_buf_set_extmark(state.state.preview_buf, ns_preview, i - 1, 0, {
				end_col = #icon,
				hl_group = icon_hl,
			})
			-- Highlight name
			vim.api.nvim_buf_set_extmark(state.state.preview_buf, ns_preview, i - 1, #icon + 1, {
				end_col = #icon + 1 + #child.name,
				hl_group = name_hl,
			})
		end
	else
		-- Preview file contents
		state.state.preview_popup.border:set_text('top', '  ' .. node.name .. ' ', 'center')
		vim.wo[state.state.preview_popup.winid].number = true
		M.preview_file(node.path)
	end
end

function M.preview_file(path)
	-- Check if binary
	local ext = vim.fn.fnamemodify(path, ':e')
	local binary_extensions = { 'png', 'jpg', 'jpeg', 'gif', 'bmp', 'ico', 'pdf', 'zip', 'tar', 'gz', 'exe', 'dll', 'so', 'dylib' }

	for _, bin_ext in ipairs(binary_extensions) do
		if ext:lower() == bin_ext then
			vim.bo[state.state.preview_buf].modifiable = true
			vim.api.nvim_buf_set_lines(state.state.preview_buf, 0, -1, false, { '[Binary file]' })
			vim.bo[state.state.preview_buf].modifiable = false
			vim.bo[state.state.preview_buf].filetype = ''
			return
		end
	end

	-- Read the start of the file (at most PREVIEW_MAX_BYTES, PREVIEW_MAX_LINES lines)
	local lines = {}
	local file = io.open(path, 'r')
	if file then
		local ok, read_err = pcall(function()
			local data = file:read(PREVIEW_MAX_BYTES) or ''
			local truncated = #data == PREVIEW_MAX_BYTES and file:read(1) ~= nil

			lines = vim.split(data, '\n', { plain = true })
			if lines[#lines] == '' then
				table.remove(lines)
			elseif truncated then
				-- The last line was cut mid-way
				table.remove(lines)
			end

			if #lines > PREVIEW_MAX_LINES then
				lines = vim.list_slice(lines, 1, PREVIEW_MAX_LINES)
				truncated = true
			end
			if truncated then
				table.insert(lines, '...')
			end
		end)
		file:close()
		if not ok then
			lines = { '[Error reading file: ' .. tostring(read_err) .. ']' }
		end
	else
		lines = { '[Cannot read file]' }
	end

	vim.bo[state.state.preview_buf].modifiable = true
	vim.api.nvim_buf_set_lines(state.state.preview_buf, 0, -1, false, lines)
	vim.bo[state.state.preview_buf].modifiable = false

	-- Set filetype for syntax highlighting
	local filetype = vim.filetype.match({ filename = path })
	vim.bo[state.state.preview_buf].filetype = filetype or ''
end

function M.close()
	if preview_timer then
		vim.fn.timer_stop(preview_timer)
		preview_timer = nil
	end
	cancel_filter_timer()
	state.reset_state()
end

-- CRUD Operations

-- Fetches git status and re-renders. Results of superseded requests, or of a
-- tree that has since been closed, are dropped.
function M.refresh_git_status()
	git_request_id = git_request_id + 1
	local request_id = git_request_id
	local root = state.state.root

	git.get_status(root, function(status_map, ignored_paths)
		vim.schedule(function()
			if request_id ~= git_request_id or state.state.root ~= root then
				return
			end

			state.state.git_status = status_map
			state.state.git_ignored = ignored_paths
			-- Only re-render if UI is still open
			if state.state.tree_buf and vim.api.nvim_buf_is_valid(state.state.tree_buf) then
				M.render_tree()
			end
		end)
	end)
end

-- Rescans only `dir_path`, the directory whose entries changed. A created or
-- renamed `changed_path` may sit in subdirectories below it (the typed name can
-- contain slashes), so the loaded directories on the way down are rescanned too.
function M.refresh_tree(dir_path, changed_path)
	local dir_node = tree_mod.find_node(state.state.tree, dir_path)
	if dir_node then
		tree_mod.refresh_directory(dir_node)
	end

	if changed_path then
		local current = dir_path
		for part in changed_path:sub(#dir_path + 2):gmatch('[^/]+') do
			current = current .. '/' .. part
			if current == changed_path then
				break
			end
			local node = tree_mod.find_node(state.state.tree, current)
			if not node then
				break
			end
			tree_mod.refresh_directory(node)
		end
	end

	-- Re-render
	M.render_tree()

	-- Refresh git status
	M.refresh_git_status()
end

function M.action_create(is_directory)
	local node = state.get_current_node()
	if not node then
		return
	end

	-- Determine parent directory and depth for inline input
	local parent_dir
	local depth
	local parent_idx

	if node.type == 'directory' then
		parent_dir = node.path
		depth = node.depth + 1
		parent_idx = state.state.current_idx

		-- Expand folder if collapsed so we can show input at end of children
		if not state.is_expanded(node.path) then
			state.set_expanded(node.path, true)
			M.render_tree()
		end
	else
		parent_dir = fs.get_parent(node.path)
		depth = node.depth
		-- Find parent folder's index for positioning
		parent_idx = tree_mod.find_parent_index(state.state.visible_lines, state.state.current_idx)
	end

	M.show_inline_input({ is_directory = is_directory, depth = depth, parent_idx = parent_idx }, function(name)
		if not name or name == '' then
			return
		end

		local new_path = parent_dir .. '/' .. name
		local ok

		if is_directory then
			ok = fs.create_directory(new_path)
		else
			ok = fs.create_file(new_path)
		end

		if ok then
			-- Expand parent and refresh
			state.set_expanded(parent_dir, true)
			M.refresh_tree(parent_dir, new_path)

			-- Try to select the new item
			vim.schedule(function()
				local idx = state.find_node_index(new_path)
				if idx then
					state.set_selection(idx)
					M.update_cursor_highlight()
					M.sync_cursor_position()
					M.preview_current()
				end
			end)
		else
			vim.notify('Failed to create ' .. name, vim.log.levels.ERROR)
		end
	end)
end

function M.action_rename()
	local node = state.get_current_node()
	if not node or node.is_root then
		return
	end

	local old_name = node.name
	local parent_dir = fs.get_parent(node.path)

	M.show_select({ 'Rename' }, { prompt = 'Rename "' .. old_name .. '"?' }, function(choice)
		if not choice then
			return
		end

		M.show_input({ prompt = 'New name', default = old_name }, function(new_name)
			if not new_name or new_name == '' or new_name == old_name then
				return
			end

			local new_path = parent_dir .. '/' .. new_name
			local ok = fs.rename(node.path, new_path)

			if ok then
				M.refresh_tree(parent_dir, new_path)

				-- Try to select the renamed item
				vim.schedule(function()
					local idx = state.find_node_index(new_path)
					if idx then
						state.set_selection(idx)
						M.update_cursor_highlight()
						M.sync_cursor_position()
						M.preview_current()
					end
				end)
			else
				vim.notify('Failed to rename ' .. old_name, vim.log.levels.ERROR)
			end
		end)
	end)
end

function M.action_delete()
	local node = state.get_current_node()
	if not node or node.is_root then
		return
	end

	local type_str = node.type == 'directory' and 'directory' or 'file'
	local prompt = string.format('Delete %s "%s"?', type_str, node.name)

	M.show_select({ 'Yes', 'No' }, { prompt = prompt }, function(choice)
		if choice ~= 'Yes' then
			return
		end

		local ok = fs.delete(node.path)

		if ok then
			M.refresh_tree(fs.get_parent(node.path))
		else
			vim.notify('Failed to delete ' .. node.name, vim.log.levels.ERROR)
		end
	end)
end

function M.action_grep_in_path()
	local node = state.get_current_node()
	if not node then
		vim.notify('No node selected', vim.log.levels.WARN)
		return
	end

	local search_path = node.path
	local is_file = node.type == 'file'

	M.close()

	-- Use defer_fn to ensure file-tree is fully closed before opening telescope
	vim.defer_fn(function()
		local ok, err = pcall(function()
			if is_file then
				-- For files, use grep_string with search empty and path filter
				require('telescope.builtin').live_grep({
					cwd = vim.fn.fnamemodify(search_path, ':h'),
					glob_pattern = vim.fn.fnamemodify(search_path, ':t'),
					prompt_title = 'Grep in ' .. vim.fn.fnamemodify(search_path, ':t'),
				})
			else
				-- For directories, search entire directory
				require('telescope.builtin').live_grep({
					cwd = search_path,
					prompt_title = 'Grep in ' .. vim.fn.fnamemodify(search_path, ':t'),
				})
			end
		end)
		if not ok then
			vim.notify('Grep error: ' .. tostring(err), vim.log.levels.ERROR)
		end
	end, 100)
end

-- Filter Mode

function M.enter_filter_mode()
	state.state.filter_mode = true

	-- Position filter input centered (command palette style)
	state.state.filter_input = Input({
		relative = 'editor',
		position = '50%',
		size = {
			width = 40,
		},
		border = {
			style = 'rounded',
			text = {
				top = ' Filter ',
				top_align = 'center',
			},
			padding = { 1, 2 },
		},
		zindex = 100,
		win_options = {
			winhighlight = 'Normal:Normal,FloatBorder:FileTreeBorder',
		},
	}, {
		prompt = ' ',
		default_value = state.state.filter_text or '',
		on_change = function(value)
			state.state.filter_text = value
			debounced_filter()
		end,
		on_submit = function(value)
			state.state.filter_text = value
			state.state.filter_mode = false
			-- Flush a pending debounced render so the tree matches the text
			if filter_timer then
				vim.fn.timer_stop(filter_timer)
				filter_timer = nil
				M.apply_filter()
			end
			M.update_tree_title()
			if state.state.filter_input then
				state.state.filter_input:unmount()
				state.state.filter_input = nil
			end
			-- Return focus to tree
			vim.api.nvim_set_current_win(state.state.tree_popup.winid)
		end,
		on_close = function()
			cancel_filter_timer()
			state.state.filter_mode = false
			state.state.filter_text = ''
			state.state.current_idx = 1
			M.update_tree_title()
			M.render_tree()
			state.state.filter_input = nil
			-- Return focus to tree
			vim.api.nvim_set_current_win(state.state.tree_popup.winid)
		end,
	})

	state.state.filter_input:mount()

	-- Add Esc mapping to close filter
	state.state.filter_input:map('i', '<Esc>', function()
		cancel_filter_timer()
		state.state.filter_mode = false
		state.state.filter_text = ''
		state.state.current_idx = 1
		M.update_tree_title()
		M.render_tree()
		if state.state.filter_input then
			state.state.filter_input:unmount()
			state.state.filter_input = nil
		end
		vim.api.nvim_set_current_win(state.state.tree_popup.winid)
	end, { noremap = true })
end

function M.update_tree_title()
	local root_name = fs.get_name(state.state.root)
	if state.state.filter_text and state.state.filter_text ~= '' then
		-- Show filter badge in title
		state.state.tree_popup.border:set_text('top', '  ' .. root_name .. '  󰈲 ' .. state.state.filter_text .. ' ', 'center')
	else
		state.state.tree_popup.border:set_text('top', '  ' .. root_name .. ' ', 'center')
	end
end

function M.apply_filter()
	-- Re-render with current filter
	M.render_tree()

	-- Reset selection to first visible item
	if #state.state.visible_lines > 0 then
		state.state.current_idx = 1
		M.update_cursor_highlight()
		M.sync_cursor_position()
		debounced_preview()
	end
end

return M
