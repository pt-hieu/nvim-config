local colors = require 'config.colors'

-- Bracket around the code block under the cursor, ending in an arrow
return {
	'shellRaining/hlchunk.nvim',
	event = { 'BufReadPre', 'BufNewFile' },
	opts = {
		chunk = {
			enable = true,
			chars = {
				horizontal_line = '─',
				vertical_line = '│',
				left_top = '╭',
				left_bottom = '╰',
				right_arrow = '>',
			},
			style = { colors.orange, colors.red },
			duration = 0,
			delay = 100,
		},
	},
	config = function(_, opts)
		-- hlchunk never closes its timers, so every cursor move leaks one. The patch must
		-- come before loopTask is required, which keeps its own reference to setTimeout.
		require('hlchunk.utils.timer').setTimeout = function(fn, delay, ...)
			local args = { ... }
			local timer = assert(vim.uv.new_timer())
			local function close()
				if not timer:is_closing() then
					timer:close()
				end
			end
			timer:start(delay, 0, function()
				close()
				vim.schedule(function()
					fn(unpack(args))
				end)
			end)
			return { stop = close }
		end

		-- With duration = 0 there is no animation, so draw every line at once instead of one per timer
		require('hlchunk.utils.loopTask').start = function(self)
			for _, args in ipairs(self.data) do
				self.fn(unpack(args))
			end
		end

		require('hlchunk').setup(opts)
	end,
}
