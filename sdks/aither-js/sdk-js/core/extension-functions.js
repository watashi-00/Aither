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

/**
 * Builds a handle whose methods are the declared extension functions.
 * Arguments and results keep the declared field names; the Runtime
 * validates both against the declaration at the boundary.
 */
export function createExtensionInterface(invoke, extensionName, declaration) {
  const handle = {};
  for (const name of Object.keys(declaration)) {
    handle[name] = async (params) => invoke(
      extensionName,
      name,
      params ?? {}
    );
  }
  return Object.freeze(handle);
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
  const declarations = [];
  const generatedNames = new Map();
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
    const returns = entry.returns
      ? typeScriptType(
          entry.returns, `${base}Result`, `${name}.returns`,
          declarations, generatedNames)
      : "void";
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
