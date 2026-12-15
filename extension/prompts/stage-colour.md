{{! The task for the Colour stage. The first text is used when a shape was approved, the second when the Shape stage was skipped. }}
{{#has_shape}}
Block in FLAT COLOURS: fill the approved shape with flat colour areas. No shading or highlights
yet. Cover exactly the shape's pixels: nothing outside it, no holes inside it.
{{/has_shape}}
{{^has_shape}}
Block in the subject in flat colour areas. No shading yet.
{{/has_shape}}
