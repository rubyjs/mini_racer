// Returns a function that copies a value and leaves out what structured clone rejects.
// Runs in its own context, so scripts cannot have changed the built-ins it uses.
(() => {
  const { apply, ownKeys, getOwnPropertyDescriptor, defineProperty } = Reflect;
  const { isArray } = Array;
  const { isError } = Error;
  const { isView } = ArrayBuffer;
  const { set: mapSet, get: mapGet, entries: mapEntries } = Map.prototype;
  const { add: setAdd, values: setValues } = Set.prototype;
  const { getTime } = Date.prototype;
  const { get: getByteLength } = getOwnPropertyDescriptor(ArrayBuffer.prototype, "byteLength");
  const { get: getSource } = getOwnPropertyDescriptor(RegExp.prototype, "source");
  const skip = Symbol();

  // Built-in methods throw if `value` is not of their class, whatever realm it is from.
  const accepts = (method, value) => {
    try {
      return apply(method, value, []), true;
    } catch {
      return false;
    }
  };
  const cloneable = (value) =>
    (isView(value) && accepts(getByteLength, value.buffer)) || accepts(getByteLength, value) ||
    accepts(getTime, value) || accepts(getSource, value) || isError(value);
  const isIndex = (key) => String(key >>> 0) === key && key !== "4294967295";

  return (root) => {
    const copies = new Map();
    const copy = (value) => {
      if (typeof value === "function") return skip;
      if (typeof value !== "object" || value === null) return value;
      const known = apply(mapGet, copies, [value]);
      if (known !== undefined) return known;
      if (cloneable(value)) return value;

      if (accepts(mapEntries, value)) {
        const result = new Map();
        apply(mapSet, copies, [value, result]);
        for (const [key, item] of apply(mapEntries, value, [])) {
          const copied = copy(item);
          if (copied !== skip) apply(mapSet, result, [key, copied]);
        }
        return result;
      }
      if (accepts(setValues, value)) {
        const result = new Set();
        apply(mapSet, copies, [value, result]);
        for (const item of apply(setValues, value, [])) {
          const copied = copy(item);
          if (copied !== skip) apply(setAdd, result, [copied]);
        }
        return result;
      }

      const list = isArray(value);
      const result = list ? [] : {};
      apply(mapSet, copies, [value, result]);
      for (const key of ownKeys(value)) {
        if (typeof key !== "string" || (list && !isIndex(key))) continue;
        const property = getOwnPropertyDescriptor(value, key);
        if (!property?.enumerable) continue;
        const item = property.get ? apply(property.get, value, []) : property.value;
        const copied = copy(item);
        if (copied === skip) continue;
        const target = list ? result.length : key;
        defineProperty(result, target, { value: copied, enumerable: true, configurable: true, writable: true });
      }
      return result;
    };
    const result = copy(root);
    return result === skip ? {} : result;
  };
})()
