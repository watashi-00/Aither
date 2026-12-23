// Typed extension function declarations.
//
// The extension developer only writes the Lua declaration beside the
// manifest. The Runtime validates it, carries it in the load metadata,
// and this module turns it into a typed handle and generated TypeScript
// declarations automatically, with no manual step in host code.

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/**
 * Reads the typed function declaration from extension load metadata.
 * Returns null when the extension declares no functions.
 */
export function declarationFromLoadMetadata(metadata) {
  if (!isRecord(metadata) || !isRecord(metadata.functions)) {
    return null;
  }
  const names = Object.keys(metadata.functions);
  if (names.length === 0) {
    return null;
  }
  return metadata.functions;
}

// Optional means the value may be absent, which only a parameter, a
// table field and the return value can represent. The transport has
// no absent array item (a null item becomes a hole in the Lua table,
// not a dense array) and no absent map value (a null value becomes a
// missing key), so the Runtime loader rejects optional on array items
// and map values. Declarations that reach this module without the
// loader (hand-built, or from an older Runtime) get the same explicit
// rejection here instead of a generated type that silently drops the
// optional marker.
function validateDeclaration(extensionName, declaration) {
  for (const name of Object.keys(declaration)) {
    const entry = declaration[name];
    if (isRecord(entry?.params)) {
      for (const field of Object.keys(entry.params)) {
        validateDeclaredType(
          extensionName, `${name}.params.${field}`, entry.params[field], null);
      }
    }
    if (entry?.returns !== undefined) {
      validateDeclaredType(
        extensionName, `${name}.returns`, entry.returns, null);
    }
  }
}

function validateDeclaredType(extensionName, path, spec, container) {
  if (!isRecord(spec)) {
    return;
  }
  if (spec.optional && container !== null) {
    const absent = container === "array items" ? "array item" : "map value";
    const containing = container === "array items" ? "array" : "map";
    const element = container === "array items" ? "item" : "value";
    throw new TypeError(
      `Extension ${extensionName} function declaration is invalid: ` +
        `${path} optional is not supported on ${container}: the ` +
        `transport has no absent ${absent}; declare optional on the ` +
        `containing ${containing} itself, or wrap each ${element} in ` +
        "a table with optional fields"
    );
  }
  if (spec.type === "array") {
    validateDeclaredType(
      extensionName, `${path}[]`, spec.items, "array items");
  } else if (spec.type === "map") {
    validateDeclaredType(
      extensionName, `${path}{}`, spec.values, "map values");
  } else if (spec.type === "table" && isRecord(spec.fields)) {
    for (const field of Object.keys(spec.fields)) {
      validateDeclaredType(
        extensionName, `${path}.${field}`, spec.fields[field], null);
    }
  }
}

/**
 * Builds a handle whose methods are the declared extension functions.
 * Arguments and results keep the declared field names; the Runtime
 * validates both against the declaration at the boundary.
 */
export function createExtensionInterface(invoke, extensionName, declaration) {
  validateDeclaration(extensionName, declaration);
  const handle = {};
  for (const name of Object.keys(declaration)) {
    handle[name] = async (params) => normalizeResult(
      declaration[name].returns,
      await invoke(extensionName, name, params ?? {})
    );
  }
  return Object.freeze(handle);
}

// An empty Lua table crosses the transport as an empty object, so a
// declared array result that came back empty is restored to an array
// here, where the declaration says what it is. Nested declared arrays
// inside tables and maps get the same treatment.
function normalizeResult(spec, value) {
  if (value === null || value === undefined
      || typeof spec !== "object" || spec === null) {
    return value;
  }
  switch (spec.type) {
    case "array":
      if (Array.isArray(value)) {
        return value.map((item) => normalizeResult(spec.items, item));
      }
      if (isRecord(value) && Object.keys(value).length === 0) {
        return [];
      }
      return value;
    case "map":
      if (!isRecord(value)) {
        return value;
      }
      return Object.fromEntries(
        Object.entries(value).map(([key, item]) => [
          key,
          normalizeResult(spec.values, item)
        ]));
    case "table":
      if (!isRecord(value) || !spec.fields) {
        return value;
      }
      return Object.fromEntries(
        Object.entries(value).map(([key, item]) => [
          key,
          key in spec.fields
            ? normalizeResult(spec.fields[key], item)
            : item
        ]));
    default:
      return value;
  }
}

function pascalCase(name) {
  return name
    .split(/[_\-.]/)
    .filter(Boolean)
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join("");
}

// Generated names stay short and predictable: params and result
// interfaces are the function name plus Params or Result, and a nested
// table interface is named after its field alone, never by stacking
// the declaration path. A table declaration may carry an explicit name
// to override the field name. Two declarations generating the same
// type name fail generation, naming both.
function registerName(name, origin, generatedNames) {
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) {
    throw new TypeError(
      `Generated type name is not a valid identifier: ${name} ` +
        `declared at ${origin}`
    );
  }
  const previous = generatedNames.get(name);
  if (previous !== undefined) {
    throw new TypeError(
      `Generated type name ${name} collides: declared at ${previous} ` +
        `and ${origin}; rename one with an explicit name in the declaration`
    );
  }
  generatedNames.set(name, origin);
}

function typeScriptType(spec, suggestedName, origin, declarations, generatedNames) {
  if (typeof spec === "string") {
    spec = { type: spec };
  }
  switch (spec.type) {
    case "string":
      return "string";
    case "integer":
    case "float":
    case "number":
      // JavaScript has one numeric type; integer declarations are
      // validated as whole numbers at the Runtime boundary.
      return "number";
    case "boolean":
      return "boolean";
    case "table": {
      if (!spec.fields || Object.keys(spec.fields).length === 0) {
        return "Record<string, unknown>";
      }
      const name = spec.name ?? suggestedName;
      declarations.push(
        interfaceSource(name, spec.fields, declarations, generatedNames, origin));
      return name;
    }
    case "array":
      return `${typeScriptType(
        spec.items, suggestedName, `${origin}[]`,
        declarations, generatedNames)}[]`;
    case "map":
      return `Record<string, ${typeScriptType(
        spec.values, suggestedName, `${origin}{}`,
        declarations, generatedNames)}>`;
    default:
      throw new TypeError(`Unknown extension declared type: ${spec.type}`);
  }
}

function interfaceSource(name, fields, declarations, generatedNames, origin) {
  registerName(name, origin, generatedNames);
  const lines = [`export interface ${name} {`];
  for (const field of Object.keys(fields).sort()) {
    const spec = fields[field];
    const optional = typeof spec === "object" && spec.optional ? "?" : "";
    const type = typeScriptType(
      spec,
      pascalCase(field),
      `${origin}.${field}`,
      declarations,
      generatedNames
    );
    lines.push(`  ${field}${optional}: ${type};`);
  }
  lines.push("}");
  return lines.join("\n");
}

/**
 * Generates TypeScript declarations for one typed extension interface
 * from the declaration read from the load metadata.
 */
export function generateExtensionTypes(
  extensionName,
  declaration,
  interfaceName
) {
  validateDeclaration(extensionName, declaration);
  const declarations = [];
  const generatedNames = new Map();
  registerName(interfaceName, "the interface name", generatedNames);
  const methods = [];
  for (const name of Object.keys(declaration).sort()) {
    const entry = declaration[name];
    const base = pascalCase(name);
    let params = "";
    if (entry.params && Object.keys(entry.params).length > 0) {
      const paramsName = `${base}Params`;
      declarations.push(interfaceSource(
        paramsName, entry.params, declarations, generatedNames,
        `${name}.params`));
      params = `params: ${paramsName}`;
    }
    let returns = entry.returns
      ? typeScriptType(
          entry.returns, `${base}Result`, `${name}.returns`,
          declarations, generatedNames)
      : "void";
    if (typeof entry.returns === "object" && entry.returns?.optional) {
      // An absent optional return crosses the transport as null.
      returns = `${returns} | null`;
    }
    if (entry.description) {
      methods.push(`  /** ${String(entry.description).replace(/\*\//g, "* /")} */`);
    }
    methods.push(`  ${name}(${params}): Promise<${returns}>;`);
  }
  const header = [
    `/** Typed interface for extension ${extensionName}.`,
    " * Generated by Aither from the extension function declaration.",
    " * Do not edit. */",
    `export interface ${interfaceName} {`,
    ...methods,
    "}"
  ].join("\n");
  return [header, ...declarations].join("\n\n") + "\n";
}
