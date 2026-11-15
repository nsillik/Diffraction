; Local override for TypeScript and TSX, appended after TypeScript's own highlights.
;
; TypeScript's highlights.scm has `((identifier) @type (#match? @type "^[A-Z]"))`. It comes after
; JavaScript's file, and the last matching pattern wins, so on its own it colours every capitalised
; identifier as a type: constants such as MAX_SIZE, values such as Math, and the name in
; `function Widget()`. Repeating JavaScript's two capitalisation rules here makes TypeScript colour these
; identifiers as JavaScript does. Type positions use type_identifier, which these rules do not touch.

((identifier) @constructor
 (#match? @constructor "^[A-Z]"))

([
    (identifier)
    (shorthand_property_identifier)
    (shorthand_property_identifier_pattern)
 ] @constant
 (#match? @constant "^[A-Z_][A-Z\\d_]+$"))
