# Numbers

- Clicking a table cell selects it (the first click on an unselected table may only select the table; click again). Double-click enters edit mode inside the cell.
- With a cell selected (not in edit mode), typing replaces its contents. `Tab` commits and moves right; `Return` commits and moves down.
- Enter data one row per `typeText` call: type the row's values separated by `\t`, then `pressKey("Return")` and check the state before the next row.
- Formulas start with `=`; read the cell back afterwards to confirm the computed value, not the formula text.
- Checkbox cells hold true/false: click the box to toggle it, or type `1` (checked) / `0` (unchecked) with the cell selected.
- Popup-menu, stepper, slider and date cells keep their format; enter values the format accepts rather than free text.
- Add rows or columns with the table's handles or the Table menu instead of typing past the edge.
- Use the sheet tabs at the top to switch sheets; confirm which sheet and table you are in before editing.
- Use `cmd+z` to undo a mistaken edit immediately rather than retyping over it.
