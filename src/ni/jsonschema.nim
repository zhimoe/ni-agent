# Minimal JSON Schema validation for sub-agent structured reports.
# Supports the common subset used by agent profiles: type, properties,
# required, items, enum, anyOf/allOf, and additionalProperties.

import std/[json, options, strutils]

const MaxSchemaDepth = 32

proc typeMatches(schemaType: string, value: JsonNode): bool =
  case schemaType
  of "object": value.kind == JObject
  of "array": value.kind == JArray
  of "string": value.kind == JString
  of "integer": value.kind == JInt
  of "number": value.kind == JInt or value.kind == JFloat
  of "boolean": value.kind == JBool
  of "null": value.kind == JNull
  else: true

proc errorAt(path: string, message: string): string =
  if path.len == 0: message else: path & ": " & message

proc validateNode(schema, value: JsonNode, path: string, depth: int, errors: var seq[string]) =
  if depth > MaxSchemaDepth:
    errors.add(errorAt(path, "schema nesting exceeds the limit"))
    return
  if schema.isNil or schema.kind != JObject:
    return

  if schema.hasKey("anyOf") and schema["anyOf"].kind == JArray:
    var matched = false
    for candidate in schema["anyOf"].items:
      var trial: seq[string] = @[]
      validateNode(candidate, value, path, depth + 1, trial)
      if trial.len == 0:
        matched = true
        break
    if not matched:
      errors.add(errorAt(path, "does not match any allowed schema"))
      return

  if schema.hasKey("allOf") and schema["allOf"].kind == JArray:
    for candidate in schema["allOf"].items:
      validateNode(candidate, value, path, depth + 1, errors)

  if schema.hasKey("type"):
    let typeNode = schema["type"]
    if typeNode.kind == JString:
      if not typeMatches(typeNode.getStr(), value):
        errors.add(errorAt(path, "expected " & typeNode.getStr()))
        return
    elif typeNode.kind == JArray:
      var matched = false
      for item in typeNode.items:
        if item.kind == JString and typeMatches(item.getStr(), value):
          matched = true
          break
      if not matched:
        errors.add(errorAt(path, "does not match any declared type"))
        return

  if schema.hasKey("enum") and schema["enum"].kind == JArray:
    var matched = false
    for item in schema["enum"].items:
      if item == value:
        matched = true
        break
    if not matched:
      errors.add(errorAt(path, "is not one of the allowed values"))

  case value.kind
  of JObject:
    if schema.hasKey("required") and schema["required"].kind == JArray:
      for item in schema["required"].items:
        if item.kind == JString and not value.hasKey(item.getStr()):
          errors.add(errorAt(path, "missing required property " & item.getStr()))
    if schema.hasKey("properties") and schema["properties"].kind == JObject:
      for key, childSchema in schema["properties"].pairs:
        if value.hasKey(key):
          validateNode(childSchema, value[key], (if path.len == 0: key else: path & "." & key),
            depth + 1, errors)
    if schema.hasKey("additionalProperties"):
      let additional = schema["additionalProperties"]
      if additional.kind == JBool and not additional.getBool():
        for key in value.keys:
          if not (schema.hasKey("properties") and schema["properties"].kind == JObject and
              schema["properties"].hasKey(key)):
            errors.add(errorAt(path, "unexpected property " & key))
      elif additional.kind == JObject:
        for key, child in value.pairs:
          if not (schema.hasKey("properties") and schema["properties"].kind == JObject and
              schema["properties"].hasKey(key)):
            validateNode(additional, child, (if path.len == 0: key else: path & "." & key),
              depth + 1, errors)
  of JArray:
    if schema.hasKey("minItems") and schema["minItems"].kind == JInt and
        value.len < schema["minItems"].getInt():
      errors.add(errorAt(path, "has fewer items than allowed"))
    if schema.hasKey("maxItems") and schema["maxItems"].kind == JInt and
        value.len > schema["maxItems"].getInt():
      errors.add(errorAt(path, "has more items than allowed"))
    if schema.hasKey("items"):
      let items = schema["items"]
      if items.kind == JObject:
        for index, child in value.elems:
          validateNode(items, child, path & "[" & $index & "]", depth + 1, errors)
      elif items.kind == JArray:
        for index, child in value.elems:
          if index < items.len:
            validateNode(items[index], child, path & "[" & $index & "]", depth + 1, errors)
  of JString:
    let text = value.getStr()
    if schema.hasKey("minLength") and schema["minLength"].kind == JInt and
        text.len < schema["minLength"].getInt():
      errors.add(errorAt(path, "is shorter than allowed"))
    if schema.hasKey("maxLength") and schema["maxLength"].kind == JInt and
        text.len > schema["maxLength"].getInt():
      errors.add(errorAt(path, "is longer than allowed"))
  of JInt, JFloat:
    let number = value.getFloat()
    if schema.hasKey("minimum") and schema["minimum"].kind in {JInt, JFloat} and
        number < schema["minimum"].getFloat():
      errors.add(errorAt(path, "is below the minimum"))
    if schema.hasKey("maximum") and schema["maximum"].kind in {JInt, JFloat} and
        number > schema["maximum"].getFloat():
      errors.add(errorAt(path, "is above the maximum"))
  else:
    discard

proc validate*(schema, value: JsonNode): seq[string] =
  ## Return validation errors; an empty result means the value matches.
  validateNode(schema, value, "$", 0, result)

proc isValid*(schema, value: JsonNode): bool =
  validate(schema, value).len == 0

proc extractJson*(text: string): tuple[value: Option[JsonNode], error: string] =
  ## Parse a model report as JSON, tolerating a surrounding Markdown fence.
  var body = text.strip()
  if body.startsWith("```"):
    let firstNewline = body.find('\n')
    if firstNewline >= 0:
      body = body[firstNewline + 1 .. ^1]
    if body.strip().endsWith("```"):
      body = body.strip()
      body = body[0 ..< body.len - 3].strip()
  if body.len == 0:
    return (none(JsonNode), "empty report")
  try:
    (some(parseJson(body)), "")
  except CatchableError as e:
    (none(JsonNode), e.msg)
