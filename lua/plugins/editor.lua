return {
	-- Auto-detect indentation
	{ 'NMAC427/guess-indent.nvim', event = 'BufReadPost' },

	-- Auto-close brackets/quotes
	{
		'windwp/nvim-autopairs',
		event = 'InsertEnter',
		opts = {},
	},

	-- Auto-close and rename HTML/XML tags
	{
		'windwp/nvim-ts-autotag',
		ft = { 'html', 'xml', 'javascript', 'javascriptreact', 'typescript', 'typescriptreact', 'vue', 'svelte' },
		config = function()
			-- Every tag edit re-parses the whole buffer, so large files are left out
			local internal = require 'nvim-ts-autotag.internal'
			local attach = internal.attach
			internal.attach = function(bufnr)
				if not require 'config.large_file'(bufnr) then
					attach(bufnr)
				end
			end
			require('nvim-ts-autotag').setup {}
		end,
	},
}
