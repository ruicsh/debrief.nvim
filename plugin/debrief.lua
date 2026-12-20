if vim.g.loaded_debrief then
  return
end
vim.g.loaded_debrief = true

require("debrief").setup()
