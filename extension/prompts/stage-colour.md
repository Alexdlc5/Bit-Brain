{{! The task for the Color stage. The first text is used when a shape was approved, the second when the Shape stage was skipped. }}
{{#has_shape}}
Block in FLAT COLORS: fill the approved shape with flat color areas. No shading or highlights
yet. Cover exactly the shape's pixels: nothing outside it, no holes inside it.
{{/has_shape}}
{{^has_shape}}
Block in the subject in flat color areas. No shading yet.
{{/has_shape}}
