# python cells

When a cell of 10 or more lines fails on a small mistake, `await cells.run(id, replacements=[(old, new)], allow_partial=True)` fixes it in place, which is cheaper than resending it. Under 10 lines, just retype it. Retype too for a new approach, or when the lines before the failure did something you wouldn't want twice.
