{{! Closes every request: the reply format. The extension checks replies against these rules whatever this text says, so change the wording, not the rules. }}
Write a JSON file named `reply.json` in this folder ({{folder}}):
```json
{"options": [{"label": "a few words on what distinguishes this option", "frames": [["ROW 1", "ROW 2", "..."]]}]}
```
- Give {{options_wanted}}. Every option's "frames" list has exactly {{frames_wanted}}.
{{#many_frames}}
- Frames are listed in order, frame 1 first.
{{/many_frames}}
- A frame is a list of exactly {{height}} rows, top to bottom. Every row is a string of exactly
  {{width}} symbols.
- To make counting easy, put one space after every 8 symbols, so a row is {{row_layout}};
  spaces are ignored.
{{#has_base}}
- Instead of a full grid, a frame may be a change list:
{{#has_draft}}
  `{"from": "current", "runs": [[x, y, "SYMBOLS"], ...]}` starts from that frame's current draft.
{{/has_draft}}
{{#has_reference}}
  `{"from": "reference", "runs": [[x, y, "SYMBOLS"], ...]}` starts from the approved artwork.
{{/has_reference}}
  x and y count from 0 at the top-left; the symbols overwrite pixels going right from (x, y);
  `.` erases a pixel; pixels you do not mention stay as they are. Spaces inside SYMBOLS are
  ignored; they do not skip pixels. To leave a pixel alone, end the run and start another.
- A full grid is always accepted. A change list is the better choice when most pixels stay as
  they are, as in a small revision or in animation frames that differ only in places: it is
  shorter to write, and everything you do not mention stays exactly as it was.
{{/has_base}}
{{#can_keep}}
- A frame may also be the string "keep" to leave it exactly as its current draft.
{{/can_keep}}
{{#shape_stage}}
- Use only `#` and `.`. Give each option a short plain label.
{{/shape_stage}}
{{^shape_stage}}
- Use only `.` and the palette symbols above. Give each option a short plain label.
{{/shape_stage}}
- Compose the rows yourself; do not generate them with a script.
- Save the file as UTF-8. In Windows PowerShell 5.1, `>` and `Out-File` write UTF-16, which is
  refused.
- Then wait until `reply.json` disappears: Aseprite takes it within a few seconds and renames it
  `reply.1.json`, `reply.2.json` and so on. Then read `result.md` in the same folder. If it says
  NOT ACCEPTED, fix exactly what it lists and write `reply.json` again. If the list ends with a
  line saying there are more problems, check the whole reply, not only the lines listed.
- If you cannot write files (a chat window), answer with the JSON in one code block instead;
  the person will paste it into Aseprite.
