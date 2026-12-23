// Runs before a snapshot script and returns a function to call after it. That function returns
// a string if the script did something that makes V8 abort, or a function that every context
// made from the snapshot has to call.
(() => {
  // Everything used after the script has to be captured now, because the script can replace it.
  const global = globalThis;
  const { defineProperty, getOwnPropertyDescriptor, hasOwn, isExtensible, setPrototypeOf } = Object;
  const { deleteProperty } = Reflect;
  const unsupported = " is not supported in Snapshot.new scripts";

  // V8 cannot write Intl objects to a snapshot.
  const intl = Intl;
  let usedIntl = false;
  const get = () => ((usedIntl = true), intl);
  const set = () => void (usedIntl = true);
  defineProperty(global, "Intl", { configurable: true, enumerable: false, get, set });

  // V8 adds these to each context it makes from a snapshot, and aborts if they are there already.
  const installed = [
    { object: Error, name: "Error", key: "stackTraceLimit", found: undefined },
    { object: Iterator, name: "Iterator", key: "concat", found: undefined },
    { object: Iterator, name: "Iterator", key: "zip", found: undefined },
    { object: Iterator, name: "Iterator", key: "zipKeyed", found: undefined },
    { object: Iterator.prototype, name: "Iterator.prototype", key: "join", found: undefined },
    { object: Iterator.prototype, name: "Iterator.prototype", key: "includes", found: undefined },
  ];
  const restore = () => {
    // Keeps these alive until the script's FinalizationRegistry callbacks have run.
    void [get, set];
    for (let i = 0; i < installed.length; i++) {
      const { object, key, found } = installed[i];
      if (found) defineProperty(object, key, found);
    }
  };

  return () => {
    if (usedIntl) return "Intl" + unsupported;
    if (!isExtensible(global)) return "Making globalThis non-extensible" + unsupported;
    let result;
    for (let i = 0; i < installed.length; i++) {
      const entry = installed[i];
      const { object, name, key } = entry;
      if (!isExtensible(object)) return "Making " + name + " non-extensible" + unsupported;
      const found = getOwnPropertyDescriptor(object, key);
      if (!found) continue;
      if (!deleteProperty(object, key)) {
        return "Making " + name + "." + key + " non-configurable" + unsupported;
      }
      entry.found = setPrototypeOf(found, null);
      result = restore;
    }
    const current = getOwnPropertyDescriptor(global, "Intl");
    if (current && hasOwn(current, "get") && current.get === get && current.set === set) {
      if (!current.configurable) return "Making globalThis.Intl non-configurable" + unsupported;
      defineProperty(global, "Intl", {
        __proto__: null, configurable: true, enumerable: false, value: intl, writable: true,
      });
    }
    return result;
  };
})()
