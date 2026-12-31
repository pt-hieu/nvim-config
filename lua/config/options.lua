-- See `:help vim.o` and `:help option-list`

-- Line numbers
vim.o.number = true
vim.o.relativenumber = true

-- Mouse
vim.o.mouse = 'a'

-- Hide mode (already in status line)
vim.o.showmode = false

-- Clipboard: yanks go to the clipboard of the device you are typing on.
-- Inside Rex, the pane's owner is the client driving it. A local client
-- (unix socket) gets pbcopy; a remote one (e.g. the Windows PC over
-- Tailscale) gets OSC 52, which Rex forwards to that device's clipboard.
-- Asking Rex takes ~10 ms, so the answer is cached: refreshed in the
-- background on focus and resize (switching devices resizes the pane), and
-- re-asked synchronously only when it is older than REX_OWNER_TTL_NS.
local REX_OWNER_TTL_NS = 5e9
local rex_client_is_remote = {}
local rex_owner = { remote = false, checked_at = nil }

-- Rex sets only REX_BLOCK in a pane; a block ID also works as the session (-s).
local function rex_owner_cmd()
	return { 'rex', 'block', 'call', '-s', vim.env.REX_BLOCK, '-b', vim.env.REX_BLOCK, 'size' }
end

-- Parses `rex block call … size` output and records whether its owner is remote.
local function record_rex_owner(stdout)
	local ok, size = pcall(vim.json.decode, stdout or '')
	local owner = ok and type(size) == 'table' and size.owner or nil
	if owner and rex_client_is_remote[owner] == nil then
		local res = vim.system({ 'rex', 'client', 'ls', '--json' }, { text = true }):wait(1000)
		local ok_ls, list = pcall(vim.json.decode, res.stdout or '')
		for _, c in ipairs(ok_ls and list.clients or {}) do
			rex_client_is_remote[c.client_id] = c.principal.transport ~= 'unix'
		end
	end
	rex_owner.remote = owner ~= nil and rex_client_is_remote[owner] == true
	rex_owner.checked_at = vim.uv.hrtime()
end

local function rex_owner_is_remote()
	if not vim.env.REX_BLOCK then
		return vim.env.SSH_TTY ~= nil
	end
	if not rex_owner.checked_at or vim.uv.hrtime() - rex_owner.checked_at > REX_OWNER_TTL_NS then
		record_rex_owner(vim.system(rex_owner_cmd(), { text = true }):wait(1000).stdout)
	end
	return rex_owner.remote
end

if vim.env.REX_BLOCK then
	vim.api.nvim_create_autocmd({ 'VimEnter', 'FocusGained', 'VimResized' }, {
		group = vim.api.nvim_create_augroup('rex-clipboard-owner', { clear = true }),
		callback = function()
			vim.system(rex_owner_cmd(), { text = true }, function(res)
				vim.schedule(function()
					record_rex_owner(res.stdout)
				end)
			end)
		end,
	})
end

-- pbcopy takes ~5 ms, which adds up when a delete is held or a macro runs, so
-- local yanks are written in the background: one pbcopy at a time, newest wins.
local pending_lines -- latest yank that pbcopy has not finished writing
local pbcopy_proc

local function write_pending()
	local lines = pending_lines
	pbcopy_proc = vim.system(
		{ 'pbcopy' },
		{ stdin = table.concat(lines, '\n') },
		vim.schedule_wrap(function()
			pbcopy_proc = nil
			if pending_lines == lines then
				pending_lines = nil
			else
				write_pending()
			end
		end)
	)
end

vim.api.nvim_create_autocmd('VimLeavePre', {
	desc = 'Finish writing the last yank to the clipboard',
	group = vim.api.nvim_create_augroup('clipboard-flush', { clear = true }),
	callback = function()
		vim.wait(1000, function()
			return pbcopy_proc == nil
		end, 5)
	end,
})

local function copy(reg)
	local osc52 = require('vim.ui.clipboard.osc52').copy(reg)
	return function(lines, regtype)
		if rex_owner_is_remote() then
			osc52(lines, regtype)
		else
			pending_lines = lines
			if not pbcopy_proc then
				write_pending()
			end
		end
	end
end

-- Paste never asks the terminal (OSC 52 reads hang in Rex). Remote, p pastes
-- the last yank; the remote device's clipboard comes in with its own paste key.
local function paste()
	if rex_owner_is_remote() then
		-- Nvim rejects a blockwise type that carries its width ("\0222"), so pass only the first character.
		return { vim.fn.split(vim.fn.getreg '"', '\n', 1), vim.fn.getregtype('"'):sub(1, 1) }
	end
	if pending_lines then
		return pending_lines
	end
	-- keepempty: the trailing newline is what marks a linewise yank.
	return vim.fn.systemlist({ 'pbpaste' }, '', 1)
end

vim.g.clipboard = {
	name = 'rex-aware',
	copy = { ['+'] = copy '+', ['*'] = copy '*' },
	paste = { ['+'] = paste, ['*'] = paste },
}

vim.schedule(function()
	vim.o.clipboard = 'unnamedplus'
end)

-- Indentation
vim.o.breakindent = true

-- Undo
vim.o.undofile = true

-- Search
vim.o.ignorecase = true
vim.o.smartcase = true

-- Sign column
vim.o.signcolumn = 'yes'

-- Timing
vim.o.updatetime = 250
vim.o.timeoutlen = 300

-- Splits
vim.o.splitright = true
vim.o.splitbelow = true

-- Whitespace display
vim.o.list = true
vim.opt.listchars = { tab = '» ', trail = '·', nbsp = '␣' }

-- Live preview for substitutions
vim.o.inccommand = 'split'

-- Cursor line
vim.o.cursorline = true

-- Confirm dialogs
vim.o.confirm = true

-- Title bar
vim.o.title = true
vim.o.titlestring = "%{fnamemodify(getcwd(), ':t')}"

-- Scroll context
vim.o.scrolloff = 10

-- Tab settings
vim.o.tabstop = 2
vim.o.shiftwidth = 2
vim.o.softtabstop = 2
vim.o.expandtab = false
