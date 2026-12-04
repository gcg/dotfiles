-- Migrated from tmux (~/.config/tmux/tmux.conf), prefix ctrl+a.
-- Theme, font and look are Rex app settings (Settings window), not init.lua options.

rex.bind("ctrl+a>ctrl+a", "pane.send_key", { key = "ctrl+a" })
rex.bind("ctrl+a>c", "client.tab.new")
rex.bind("ctrl+a>shift+'", "pane.split", { direction = "down" })
rex.bind("ctrl+a>shift+5", "pane.split", { direction = "right" })
rex.bind("ctrl+a>shift+r", "client.config.reload")
rex.bind("ctrl+a>shift+h", "session.switch")
