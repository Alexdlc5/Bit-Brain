{{! The task for the Detail stage. The first text is used when there is a draft (normally the approved flat colours), the second when there is none. }}
{{#has_draft}}
Add DETAIL to the current draft shown below (usually the flat colours the person approved): shading,
highlights, small features, and an outline only if the style calls for one. Work on that draft, not
from scratch: keep its outer shape and its colour areas, and make the changes inside them.
{{/has_draft}}
{{^has_draft}}
Draw the subject with DETAIL: shading, highlights, small features, and an outline only if the style
calls for one.
{{/has_draft}}
