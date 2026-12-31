return {
	'rebelot/heirline.nvim',
	dependencies = { 'nvim-tree/nvim-web-devicons' },
	config = function()
		local conditions = require 'heirline.conditions'
		local utils = require 'heirline.utils'

		-- Aura theme colors
		local colors = vim.tbl_extend('force', require 'config.colors', { fg = '#edecee' })

		-- Mode colors
		local mode_colors = {
			n = colors.purple,
			i = colors.green,
			v = colors.pink,
			V = colors.pink,
			['\22'] = colors.pink,
			c = colors.orange,
			s = colors.blue,
			S = colors.blue,
			['\19'] = colors.blue,
			R = colors.red,
			r = colors.red,
			['!'] = colors.orange,
			t = colors.green,
		}

		require('heirline').setup {
			opts = {
				colors = colors,
			},
			statusline = {
				-- Mode color shared by the separators and progress
				init = function(self)
					self.mode_color = mode_colors[vim.fn.mode(1):sub(1, 1)] or colors.purple
				end,

				-- Mode
				{
					init = function(self)
						self.mode = vim.fn.mode(1)
					end,
					static = {
						mode_names = {
							n = 'NORMAL',
							no = 'N-PENDING',
							i = 'INSERT',
							ic = 'INSERT',
							v = 'VISUAL',
							V = 'V-LINE',
							['\22'] = 'V-BLOCK',
							c = 'COMMAND',
							s = 'SELECT',
							S = 'S-LINE',
							['\19'] = 'S-BLOCK',
							R = 'REPLACE',
							Rv = 'V-REPLACE',
							cv = 'EX',
							ce = 'EX',
							r = 'REPLACE',
							rm = 'MORE',
							['r?'] = 'CONFIRM',
							['!'] = 'SHELL',
							t = 'TERMINAL',
						},
					},
					provider = function(self)
						return '  ' .. (self.mode_names[self.mode] or self.mode) .. '  '
					end,
					hl = function(self)
						local mode = self.mode:sub(1, 1)
						return { bg = mode_colors[mode] or colors.purple, fg = colors.black, bold = true }
					end,
					update = { 'ModeChanged', pattern = '*:*' },
				},

				-- Mode separator
				{
					provider = '',
					hl = function(self)
						return { fg = self.mode_color, bg = colors.bg }
					end,
				},

				-- Diff (from gitsigns)
				{
					condition = function()
						return vim.b.gitsigns_status_dict ~= nil
					end,
					init = function(self)
						self.status = vim.b.gitsigns_status_dict or {}
					end,
					{
						provider = function(self)
							local added = self.status.added or 0
							return added > 0 and (' +' .. added) or ''
						end,
						hl = { fg = colors.green, bg = colors.black },
					},
					{
						provider = function(self)
							local changed = self.status.changed or 0
							return changed > 0 and (' ~' .. changed) or ''
						end,
						hl = { fg = colors.orange, bg = colors.black },
					},
					{
						provider = function(self)
							local removed = self.status.removed or 0
							return removed > 0 and (' -' .. removed) or ''
						end,
						hl = { fg = colors.red, bg = colors.black },
					},
					{ provider = ' ', hl = { bg = colors.black } },
				},

				-- Diagnostics
				{
					-- Runs on every redraw; conditions.has_diagnostics copies every diagnostic
					condition = function()
						return next(vim.diagnostic.count(0)) ~= nil
					end,
					static = {
						error_icon = '󰅚 ',
						warn_icon = '󰀪 ',
						info_icon = '󰋽 ',
						hint_icon = '󰌶 ',
					},
					init = function(self)
						local counts = vim.diagnostic.count(0)
						self.errors = counts[vim.diagnostic.severity.ERROR] or 0
						self.warnings = counts[vim.diagnostic.severity.WARN] or 0
						self.hints = counts[vim.diagnostic.severity.HINT] or 0
						self.info = counts[vim.diagnostic.severity.INFO] or 0
					end,
					update = { 'DiagnosticChanged', 'BufEnter' },
					{
						provider = function(self)
							return self.errors > 0 and (self.error_icon .. self.errors .. ' ') or ''
						end,
						hl = { fg = colors.red, bg = colors.black },
					},
					{
						provider = function(self)
							return self.warnings > 0 and (self.warn_icon .. self.warnings .. ' ') or ''
						end,
						hl = { fg = colors.orange, bg = colors.black },
					},
					{
						provider = function(self)
							return self.info > 0 and (self.info_icon .. self.info .. ' ') or ''
						end,
						hl = { fg = colors.blue, bg = colors.black },
					},
					{
						provider = function(self)
							return self.hints > 0 and (self.hint_icon .. self.hints .. ' ') or ''
						end,
						hl = { fg = colors.green, bg = colors.black },
					},
				},

				-- Filename (fills available space)
				{
					provider = function()
						local filename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t')
						if filename == '' then
							return '[No Name]'
						end
						return ' ' .. filename
					end,
					hl = { fg = colors.white, bg = colors.black },
					update = { 'BufEnter', 'BufFilePost' },
				},
				{
					provider = function()
						if vim.bo.modified then
							return ' ●'
						elseif vim.bo.readonly then
							return ' '
						end
						return ''
					end,
					hl = { fg = colors.orange, bg = colors.black },
					update = { 'BufEnter', 'BufModifiedSet', 'OptionSet' },
				},
				{ provider = '%=', hl = { bg = colors.black } },

				-- LSP clients
				{
					condition = conditions.lsp_attached,
					update = { 'LspAttach', 'LspDetach', 'BufEnter' },
					static = {
						lsp_labels = {
							ts_ls = 'TS',
							tsgo = 'TSGo',
							eslint = 'ESLint',
							lua_ls = 'Lua',
							jsonls = 'JSON',
							typos_lsp = 'Typos',
						},
					},
					provider = function(self)
						local clients = vim.lsp.get_clients { bufnr = 0 }
						if #clients == 0 then
							return ''
						end
						local names = {}
						for _, client in ipairs(clients) do
							local label = self.lsp_labels[client.name] or client.name
							table.insert(names, label)
						end
						return ' ' .. table.concat(names, ', ') .. ' '
					end,
					hl = { fg = colors.black, bg = colors.blue },
				},

				-- Filetype with devicon
				{
					init = function(self)
						local filename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t')
						local extension = vim.fn.fnamemodify(filename, ':e')
						self.icon, self.icon_color = require('nvim-web-devicons').get_icon_color(filename, extension, { default = true })
					end,
					provider = function(self)
						local ft = vim.bo.filetype
						if ft == '' then
							return ''
						end
						return ' ' .. (self.icon or '') .. ' ' .. ft .. ' '
					end,
					hl = { fg = colors.black, bg = colors.green },
					update = { 'BufEnter', 'BufFilePost', 'FileType' },
				},

				-- Right separator
				{
					provider = '',
					hl = function(self)
						return { fg = self.mode_color, bg = colors.bg }
					end,
				},

				-- Progress
				{
					provider = '  %3p%%  ',
					hl = function(self)
						return { bg = self.mode_color, fg = colors.black }
					end,
				},

				-- Location separator
				{
					provider = '',
					hl = function(self)
						return { fg = colors.black, bg = self.mode_color }
					end,
				},

				-- Location
				{
					provider = '  %l:%c  ',
					hl = { bg = colors.black, fg = colors.white, bold = true },
				},
			},
		}
	end,
}
