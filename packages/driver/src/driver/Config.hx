package driver;

import driver.BundleSpec.DefineValue;
import driver.BundleSpec.RuntimeSpec;
import driver.Project.RootsDormant;
import driver.Project.RootsOnlyIn;
import driver.Project.RootsPolicy;
import registry.Json;
import registry.Json.JsonField;
import registry.Json.JsonValue;
import registry.JsonException;

private typedef RawSourceSet = {
    name:String,
    extendsSets:Array<String>,
    packages:Array<String>,
    types:Array<String>,
    excludeTypes:Array<String>,
    discover:Array<Discovery>
};

/** Parses the project file without host I/O or reflection. */
class Config {
    static final PROJECT_FIELDS = [
        "outRoot", "resultsDir", "baseline", "sourceRoots", "sourceSets",
        "rootsFile", "haxeArgs", "defines", "bundles", "defaults", "targetDefaults", "rootsPolicy"
    ];
    static final DEFAULT_BUNDLE_FIELDS = [
        "precision", "haxeArgs", "rootsFile", "sourceSet", "build", "run", "package",
        "test", "compare", "afterGen", "mavenPublication", "kmpPublication",
        "dependsOn", "dependencyMode", "dependencyPaths",
        "defines", "sourceRoots", "runtime", "swiftTestImport", "emitOrigins"
    ];
    static final BUNDLE_FIELDS = [
        "id", "target",
        "precision", "haxeArgs", "rootsFile", "sourceSet", "build", "run", "package",
        "test", "compare", "afterGen", "mavenPublication", "kmpPublication",
        "dependsOn", "dependencyMode", "dependencyPaths",
        "defines", "sourceRoots", "runtime", "swiftTestImport", "emitOrigins"
    ];
    static final SOURCE_SET_FIELDS = ["extends", "packages", "types", "excludeTypes", "discover"];
    static final DISCOVER_FIELDS = ["root", "packages", "suffix"];
    static final STEP_FIELDS = ["args", "env", "cargoArgs"];
    static final COMMAND_FIELDS = ["command", "args", "env"];
    static final PACKAGE_FIELDS = [
        "name", "version", "license", "npmName", "cargoName", "pubName",
        "mavenName", "swiftUrl", "swiftPath", "mavenGroup", "artifactStem", "shell"
    ];
    static final RUNTIME_FIELDS = ["import", "emit"];
    static final ROOTS_POLICY_FIELDS = ["onlyIn", "dormant"];
    static final ONLY_IN_FIELDS = ["scope", "module"];
    static final DORMANT_FIELDS = ["target", "module"];
    static final TARGETS = ["haxe", "ts", "kotlin", "rust", "swift", "dart"];
    static final SHELL_VALUES = ["none", "emit"];

    static function isBrbrTarget(target:String):Bool {
        return target == "ts" || target == "kotlin" || target == "rust" || target == "swift" || target == "dart";
    }

    static function forbiddenBrbrFlagSuggestion(arg:String):Null<String> {
        if (arg == "-D" || arg == "--define"
            || (StringTools.startsWith(arg, "-D") && arg.length > 2)
            || StringTools.startsWith(arg, "--define=")) {
            return 'use "defines" (or structured fields such as "runtime", "package", "emitOrigins", "swiftTestImport", "precision")';
        }
        if (arg == "--macro" || StringTools.startsWith(arg, "--macro=")) {
            return 'use "sourceSet" (packages, types, or discover)';
        }
        if (arg == "-cp" || arg == "--class-path"
            || StringTools.startsWith(arg, "-cp=")
            || StringTools.startsWith(arg, "--class-path=")) {
            return 'use "sourceRoots"';
        }
        if (arg == "-lib" || arg == "--library"
            || StringTools.startsWith(arg, "-lib=")
            || StringTools.startsWith(arg, "--library=")) {
            return 'use "dependsOn" or structured dependency fields';
        }
        if (arg == "-js" || StringTools.startsWith(arg, "-js=")) {
            return 'output target and path are controlled by "target" and "outRoot"';
        }
        if (arg == "--interp" || StringTools.startsWith(arg, "--interp=")) {
            return 'use target "haxe" instead of passing --interp to a brbr target';
        }
        if (arg == "-main" || StringTools.startsWith(arg, "-main=")) {
            return 'use "sourceSet" (types/packages) instead of -main';
        }
        return null;
    }

    static function validateBrbrHaxeArgs(args:Array<String>, where:String, target:String):Void {
        for (arg in args) {
            final suggestion = forbiddenBrbrFlagSuggestion(arg);
            if (suggestion != null) {
                fail('$where: raw compiler flag "$arg" is not allowed on brbr target "$target"; $suggestion');
            }
        }
    }

    static function failIf(condition:Bool, message:String):String {
        return condition ? failAndReturn(message) : "";
    }

    static function failAndReturn(message:String):String {
        fail(message);
        return "";
    }

    static function fail(message:String):Void {
        throw new DriverException(InvalidConfig(message));
    }

    static function invalidObject(where:String):Array<JsonField> {
        fail('$where must be one JSON object');
        return [];
    }

    static function invalidArray(where:String):Array<JsonValue> {
        fail('$where must be an array');
        return [];
    }

    static function invalidString(where:String, name:String, required:Bool):String {
        if (required) fail('$where: missing required field "$name" (a string)');
        else fail('$where: field "$name" must be a string');
        return "";
    }

    static function requiredValue(value:JsonValue, message:String):String {
        final text = Json.stringValue(value);
        if (text == null) {
            fail(message);
            return "";
        }
        return text;
    }

    static function requiredBool(value:JsonValue, message:String):Bool {
        final result = Json.boolValue(value);
        if (result == null) {
            fail(message);
            return false;
        }
        return result;
    }

    static function isNull(value:JsonValue):Bool {
        return switch (value) {
            case JNull: true;
            case _: false;
        };
    }

    static function stripComments(text:String):String {
        var result = "";
        var inString = false;
        var index = 0;
        while (index < text.length) {
            final code = text.charCodeAt(index);
            if (inString && code == 92 && index + 1 < text.length) {
                result += String.fromCharCode(code) + String.fromCharCode(text.charCodeAt(index + 1));
                index += 2;
                continue;
            }
            if (code == 34) inString = !inString;
            if (!inString && code == 47 && index + 1 < text.length && text.charCodeAt(index + 1) == 47) {
                while (index < text.length && text.charCodeAt(index) != 10) index++;
                continue;
            }
            result += String.fromCharCode(code);
            index++;
        }
        return result;
    }

    static function fieldsOf(value:JsonValue, where:String):Array<JsonField> {
        final fields = Json.objectFields(value);
        return fields == null ? invalidObject(where) : fields;
    }

    static function array(value:JsonValue, where:String):Array<JsonValue> {
        final values = Json.arrayValues(value);
        return values == null ? invalidArray(where) : values;
    }

    static function field(fields:Array<JsonField>, name:String):JsonValue {
        for (item in fields) if (item.name == name) return item.value;
        return JNull;
    }

    static function has(fields:Array<JsonField>, name:String):Bool {
        for (item in fields) if (item.name == name) return true;
        return false;
    }

    static function checkFields(fields:Array<JsonField>, allowed:Array<String>, where:String):Void {
        for (item in fields) if (allowed.indexOf(item.name) < 0) {
            fail('$where: unknown field "${item.name}"; the accepted fields are ${allowed.join(", ")}');
        }
    }

    static function requiredString(fields:Array<JsonField>, name:String, where:String):String {
        final value = field(fields, name);
        final text = Json.stringValue(value);
        if (text == null) return invalidString(where, name, true);
        return text + "";
    }

    static function optionalString(fields:Array<JsonField>, name:String, where:String):Null<String> {
        if (!has(fields, name)) return null;
        final value = field(fields, name);
        final text = Json.stringValue(value);
        if (text == null) {
            invalidString(where, name, false);
            return null;
        }
        return text;
    }

    static function packageOverride(fields:Array<JsonField>, name:String, where:String):String {
        final value = optionalString(fields, name, where);
        if (value == null) return "";
        if (value == "") fail('$where: field "$name" must not be empty');
        return value;
    }

    public static function ecosystemName(target:String, name:String, npmName:String, cargoName:String,
            pubName:String, mavenName:String):String {
        if (target == "ts" && npmName != "") return npmName;
        if (target == "rust" && cargoName != "") return cargoName;
        if (target == "dart" && pubName != "") return pubName;
        if (target == "kotlin" && mavenName != "") return mavenName;
        return name;
    }

    static function strings(fields:Array<JsonField>, name:String, where:String):Array<String> {
        if (!has(fields, name)) return [];
        final values = array(field(fields, name), '$where: field "$name"');
        final result:Array<String> = [];
        for (value in values) {
            final text = requiredValue(value, '$where: field "$name" must be an array of strings');
            result.push(text);
        }
        return result;
    }

    static function appendUnique(target:Array<String>, items:Array<String>):Void {
        for (item in items) {
            if (target.indexOf(item) < 0) target.push(item);
        }
    }

    /** Filters out any type path listed in excludeTypes, preserving order. */
    public static function applyExcludeTypes(types:Array<String>, excludeTypes:Null<Array<String>>):Array<String> {
        if (excludeTypes == null || excludeTypes.length == 0) return types.copy();
        final out:Array<String> = [];
        for (typePath in types) {
            if (excludeTypes.indexOf(typePath) < 0) out.push(typePath);
        }
        return out;
    }

    static function validModulePath(path:String):Bool {
        if (path == "") return false;
        var segmentStart = true;
        for (index in 0...path.length) {
            final code = path.charCodeAt(index);
            if (code == 46) {
                if (segmentStart) return false;
                segmentStart = true;
                continue;
            }
            final letter = (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code == 95;
            final digit = code >= 48 && code <= 57;
            if (!letter && (!digit || segmentStart)) return false;
            segmentStart = false;
        }
        return !segmentStart;
    }

    static function sourcePaths(fields:Array<JsonField>, key:String, name:String):Array<String> {
        final paths = strings(fields, key, 'boring.json: source set "$name"');
        final seen:Array<String> = [];
        for (path in paths) {
            if (!validModulePath(path)) fail('boring.json: source set "$name": $key entry "$path" must be a nonempty dotted Haxe path');
            if (seen.indexOf(path + "") >= 0) fail('boring.json: source set "$name": duplicate $key entry "$path"');
            seen.push(path);
        }
        return paths;
    }

    static function parseExtends(fields:Array<JsonField>, name:String):Array<String> {
        if (!has(fields, "extends")) return [];
        final where = 'boring.json: source set "$name"';
        final raw = field(fields, "extends");
        final single = Json.stringValue(raw);
        if (single != null) {
            if (single == "") fail('$where: field "extends" must not be empty');
            return [single];
        }
        final values = Json.arrayValues(raw);
        if (values == null) {
            fail('$where: field "extends" must be a string or an array of strings');
            return [];
        }
        final out:Array<String> = [];
        for (value in values) {
            final parent = requiredValue(value, '$where: field "extends" must be a string or an array of strings');
            if (parent == "") fail('$where: field "extends" must not contain an empty name');
            if (out.indexOf(parent) >= 0) fail('$where: field "extends" lists "$parent" twice');
            out.push(parent);
        }
        return out;
    }

    static function validRelativeRoot(root:String):Bool {
        if (root == "" || root.charAt(0) == "/") return false;
        for (part in root.split("/")) {
            if (part == "" || part == "." || part == "..") return false;
            for (index in 0...part.length) {
                final code = part.charCodeAt(index);
                final letter = (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
                final digit = code >= 48 && code <= 57;
                if (!letter && !digit && code != 95 && code != 45 && code != 46) return false;
            }
        }
        return true;
    }

    static function discoverRules(fields:Array<JsonField>, name:String):Array<Discovery> {
        final rules:Array<Discovery> = [];
        if (!has(fields, "discover")) return rules;
        final values = array(field(fields, "discover"), 'boring.json: source set "$name": field "discover"');
        for (entry in values) {
            final where = 'boring.json: source set "$name": discover';
            final ruleFields = fieldsOf(entry, where);
            checkFields(ruleFields, DISCOVER_FIELDS, where);
            final root = requiredString(ruleFields, "root", where);
            if (!validRelativeRoot(root)) fail('$where: root "$root" must be a nonempty project-relative directory');
            if (!has(ruleFields, "packages")) fail('$where: field "packages" must name at least one package');
            final packages = sourcePaths(ruleFields, "packages", name);
            if (packages.length == 0) fail('$where: field "packages" must name at least one package');
            final suffix = requiredString(ruleFields, "suffix", where);
            failIf(!validModulePath(suffix) || suffix.indexOf(".") >= 0, '$where: suffix "$suffix" must be a nonempty Haxe identifier');
            for (prior in rules) {
                if (prior.root == root && prior.suffix == suffix) {
                    for (pack in packages) failIf(prior.packages.indexOf(pack + "") >= 0, '$where: duplicate package "$pack" for root "$root" and suffix "$suffix"');
                }
            }
            rules.push({root: root, packages: packages, suffix: suffix});
        }
        return rules;
    }

    static function rawSourceSetByName(raws:Array<RawSourceSet>, name:String):Null<RawSourceSet> {
        for (item in raws) if (item.name == name) return item;
        return null;
    }

    static function resolvedSourceSetByName(resolved:Array<SourceSet>, name:String):Null<SourceSet> {
        for (item in resolved) if (item.name == name) return item;
        return null;
    }

    static function mergeDiscoverRules(target:Array<Discovery>, incoming:Array<Discovery>):Void {
        for (rule in incoming) {
            var matched:Null<Discovery> = null;
            for (existing in target) {
                if (existing.root == rule.root && existing.suffix == rule.suffix) {
                    matched = existing;
                    break;
                }
            }
            if (matched == null) {
                target.push({root: rule.root, packages: rule.packages.copy(), suffix: rule.suffix});
            } else {
                appendUnique(matched.packages, rule.packages);
            }
        }
    }

    static function resolveSourceSet(raw:RawSourceSet, raws:Array<RawSourceSet>,
            resolved:Array<SourceSet>, visiting:Array<String>):SourceSet {
        final cached = resolvedSourceSetByName(resolved, raw.name);
        if (cached != null) return cached;
        final cycleStart = visiting.indexOf(raw.name);
        if (cycleStart >= 0) {
            final cycle = visiting.slice(cycleStart).concat([raw.name]);
            fail('boring.json: sourceSet cycle: ${cycle.join(" -> ")}');
        }
        visiting.push(raw.name);
        final packages:Array<String> = [];
        final types:Array<String> = [];
        final excludeTypes:Array<String> = [];
        final discover:Array<Discovery> = [];
        for (parentName in raw.extendsSets) {
            final parentRaw = rawSourceSetByName(raws, parentName);
            if (parentRaw == null) {
                fail('boring.json: source set "${raw.name}": unknown parent source set "$parentName"');
                continue;
            }
            final parent = resolveSourceSet(parentRaw, raws, resolved, visiting);
            appendUnique(packages, parent.packages);
            appendUnique(types, parent.types);
            if (parent.excludeTypes != null) appendUnique(excludeTypes, parent.excludeTypes);
            mergeDiscoverRules(discover, parent.discover);
        }
        appendUnique(packages, raw.packages);
        appendUnique(types, raw.types);
        appendUnique(excludeTypes, raw.excludeTypes);
        mergeDiscoverRules(discover, raw.discover);
        visiting.pop();
        final filteredTypes = applyExcludeTypes(types, excludeTypes);
        final result:SourceSet = {
            name: raw.name,
            packages: packages,
            types: filteredTypes,
            discover: discover,
            extendsSets: raw.extendsSets.copy(),
            excludeTypes: excludeTypes
        };
        resolved.push(result);
        return result;
    }

    static function parseSourceSets(fields:Array<JsonField>):Array<SourceSet> {
        final raws:Array<RawSourceSet> = [];
        if (!has(fields, "sourceSets")) return [];
        final entries = fieldsOf(field(fields, "sourceSets"), 'boring.json: field "sourceSets"');
        for (entry in entries) {
            final name = entry.name;
            if (name == "") fail('boring.json: source set name must not be empty');
            for (set in raws) if (set.name == name) fail('boring.json: duplicate source set "$name"');
            final values = fieldsOf(entry.value, 'boring.json: source set "$name"');
            checkFields(values, SOURCE_SET_FIELDS, 'boring.json: source set "$name"');
            final extendsSets = parseExtends(values, name);
            final packages = sourcePaths(values, "packages", name);
            final types = sourcePaths(values, "types", name);
            final excludeTypes = sourcePaths(values, "excludeTypes", name);
            final discover = discoverRules(values, name);
            if (extendsSets.length == 0 && packages.length == 0 && types.length == 0 && discover.length == 0) {
                fail('boring.json: source set "$name" needs at least one package, type, discover rule, or extends');
            }
            raws.push({
                name: name,
                extendsSets: extendsSets,
                packages: packages,
                types: types,
                excludeTypes: excludeTypes,
                discover: discover
            });
        }
        final resolved:Array<SourceSet> = [];
        for (raw in raws) resolveSourceSet(raw, raws, resolved, []);
        return resolved;
    }

    static function parseRootsPolicy(fields:Array<JsonField>):RootsPolicy {
        if (!has(fields, "rootsPolicy")) return {onlyIn: [], dormant: []};
        final where = 'boring.json: rootsPolicy';
        final policyFields = fieldsOf(field(fields, "rootsPolicy"), where);
        checkFields(policyFields, ROOTS_POLICY_FIELDS, where);
        final onlyIn:Array<RootsOnlyIn> = [];
        if (has(policyFields, "onlyIn")) {
            final items = array(field(policyFields, "onlyIn"), '$where: field "onlyIn"');
            for (item in items) {
                final itemWhere = '$where: onlyIn entry';
                final itemFields = fieldsOf(item, itemWhere);
                checkFields(itemFields, ONLY_IN_FIELDS, itemWhere);
                final scope = requiredString(itemFields, "scope", itemWhere);
                if (scope == "") fail('$itemWhere: field "scope" must not be empty');
                final module = requiredString(itemFields, "module", itemWhere);
                if (module == "") fail('$itemWhere: field "module" must not be empty');
                onlyIn.push({scope: scope, module: module});
            }
        }
        final dormant:Array<RootsDormant> = [];
        if (has(policyFields, "dormant")) {
            final items = array(field(policyFields, "dormant"), '$where: field "dormant"');
            for (item in items) {
                final itemWhere = '$where: dormant entry';
                final itemFields = fieldsOf(item, itemWhere);
                checkFields(itemFields, DORMANT_FIELDS, itemWhere);
                final target = requiredString(itemFields, "target", itemWhere);
                if (target == "") fail('$itemWhere: field "target" must not be empty');
                if (TARGETS.indexOf(target) < 0) fail('$itemWhere: field "target" must be one of ${TARGETS.join(", ")}');
                final module = requiredString(itemFields, "module", itemWhere);
                if (module == "") fail('$itemWhere: field "module" must not be empty');
                dormant.push({target: target, module: module});
            }
        }
        return {onlyIn: onlyIn, dormant: dormant};
    }

    static function env(fields:Array<JsonField>, where:String):Array<EnvVar> {
        if (!has(fields, "env")) return [];
        final values = fieldsOf(field(fields, "env"), '$where: field "env"');
        final result:Array<EnvVar> = [];
        for (item in values) {
            final value = requiredValue(item.value, '$where: env "${item.name}" must be a string');
            result.push(new EnvVar(item.name, value));
        }
        return result;
    }

    static function setEnvVar(list:Array<EnvVar>, key:String, value:String):Void {
        for (i in 0...list.length) {
            if (list[i].key == key) {
                list[i] = new EnvVar(key, value);
                return;
            }
        }
        list.push(new EnvVar(key, value));
    }

    static function removeEnvVar(list:Array<EnvVar>, key:String):Void {
        var i = 0;
        while (i < list.length) {
            if (list[i].key == key) list.splice(i, 1);
            else i++;
        }
    }

    static function mergeStep(layers:Array<Array<JsonField>>, name:String, where:String):StepOverride {
        var args:Array<String> = [];
        var envList:Array<EnvVar> = [];
        var cargoArgs:Null<Array<String>> = null;
        for (layer in layers) {
            if (!has(layer, name)) continue;
            final raw = field(layer, name);
            if (isNull(raw)) {
                args = [];
                envList = [];
                cargoArgs = null;
                continue;
            }
            final stepWhere = '$where: $name';
            final values = fieldsOf(raw, '$where: field "$name"');
            checkFields(values, STEP_FIELDS, stepWhere);
            if (has(values, "args")) {
                final argsRaw = field(values, "args");
                args = isNull(argsRaw) ? [] : strings(values, "args", stepWhere);
            }
            if (has(values, "cargoArgs")) {
                final cargoRaw = field(values, "cargoArgs");
                cargoArgs = isNull(cargoRaw) ? null : strings(values, "cargoArgs", stepWhere);
            }
            if (has(values, "env")) {
                final envRaw = field(values, "env");
                if (isNull(envRaw)) {
                    envList = [];
                } else {
                    final envFields = fieldsOf(envRaw, '$stepWhere: field "env"');
                    for (item in envFields) {
                        if (isNull(item.value)) {
                            removeEnvVar(envList, item.name);
                        } else {
                            final value = requiredValue(item.value, '$stepWhere: env "${item.name}" must be a string');
                            setEnvVar(envList, item.name, value);
                        }
                    }
                }
            }
        }
        return new StepOverride(args, envList, cargoArgs);
    }

    static function command(fields:Array<JsonField>, name:String, where:String):Null<CommandStep> {
        if (!has(fields, name)) return null;
        final raw = field(fields, name);
        if (isNull(raw)) return null;
        final values = fieldsOf(raw, '$where: field "$name"');
        checkFields(values, COMMAND_FIELDS, '$where: $name');
        final command = requiredString(values, "command", '$where: $name');
        if (command == "") fail('$where: $name command must not be empty');
        return new CommandStep(command, strings(values, "args", '$where: $name'), env(values, '$where: $name'));
    }

    static function mergeCommand(layers:Array<Array<JsonField>>, name:String, where:String):Null<CommandStep> {
        var result:Null<CommandStep> = null;
        for (layer in layers) {
            if (!has(layer, name)) continue;
            result = command(layer, name, where);
        }
        return result;
    }

    static function mergeNullableString(layers:Array<Array<JsonField>>, name:String, where:String):Null<String> {
        var result:Null<String> = null;
        for (layer in layers) {
            if (!has(layer, name)) continue;
            final value = field(layer, name);
            if (isNull(value)) {
                result = null;
            } else {
                final text = Json.stringValue(value);
                if (text == null) {
                    invalidString(where, name, false);
                    return null;
                }
                result = text;
            }
        }
        return result;
    }

    static function hasNonNullField(layers:Array<Array<JsonField>>, name:String):Bool {
        var active = false;
        for (layer in layers) {
            if (!has(layer, name)) continue;
            active = !isNull(field(layer, name));
        }
        return active;
    }

    static function mergeNullableBool(layers:Array<Array<JsonField>>, name:String, where:String):Null<Bool> {
        var result:Null<Bool> = null;
        for (layer in layers) {
            if (!has(layer, name)) continue;
            final value = field(layer, name);
            if (isNull(value)) {
                result = null;
            } else {
                result = requiredBool(value, '$where: field "$name" must be a boolean');
            }
        }
        return result;
    }

    static function mergeDefines(layers:Array<Array<JsonField>>, where:String):Map<String, DefineValue> {
        var defines = new Map<String, DefineValue>();
        for (layer in layers) {
            if (!has(layer, "defines")) continue;
            final raw = field(layer, "defines");
            if (isNull(raw)) {
                defines = new Map<String, DefineValue>();
                continue;
            }
            final entries = fieldsOf(raw, '$where: field "defines"');
            for (entry in entries) {
                if (entry.name == "") fail('$where: defines key must not be empty');
                switch (entry.value) {
                    case JBool(true):
                        defines.set(entry.name, Flag);
                    case JBool(false):
                        defines.remove(entry.name);
                    case JString(v):
                        defines.set(entry.name, Value(v));
                    case _:
                        fail('$where: defines."${entry.name}" must be a string or boolean');
                }
            }
        }
        return defines;
    }

    static function mergeRuntime(layers:Array<Array<JsonField>>, where:String):Null<RuntimeSpec> {
        var importPath:Null<String> = null;
        var emit:Null<String> = null;
        var seenAny = false;
        for (layer in layers) {
            if (!has(layer, "runtime")) continue;
            final raw = field(layer, "runtime");
            if (isNull(raw)) {
                importPath = null;
                emit = null;
                seenAny = false;
                continue;
            }
            seenAny = true;
            final rtWhere = '$where: runtime';
            final rtFields = fieldsOf(raw, rtWhere);
            checkFields(rtFields, RUNTIME_FIELDS, rtWhere);
            if (has(rtFields, "import")) {
                final v = field(rtFields, "import");
                if (isNull(v)) {
                    importPath = null;
                } else {
                    final s = Json.stringValue(v);
                    if (s == null) invalidString(rtWhere, "import", false);
                    importPath = s;
                }
            }
            if (has(rtFields, "emit")) {
                final v = field(rtFields, "emit");
                if (isNull(v)) {
                    emit = null;
                } else {
                    final s = Json.stringValue(v);
                    if (s == null) invalidString(rtWhere, "emit", false);
                    emit = s;
                }
            }
        }
        if (!seenAny || (importPath == null && emit == null)) return null;
        return {importPath: importPath, emit: emit};
    }

    static function setJsonField(fields:Array<JsonField>, name:String, value:JsonValue):Void {
        for (i in 0...fields.length) {
            if (fields[i].name == name) {
                fields[i] = {name: name, value: value};
                return;
            }
        }
        fields.push({name: name, value: value});
    }

    static function removeJsonField(fields:Array<JsonField>, name:String):Void {
        var i = 0;
        while (i < fields.length) {
            if (fields[i].name == name) fields.splice(i, 1);
            else i++;
        }
    }

    static function mergePackageFields(layers:Array<Array<JsonField>>, where:String):Null<Array<JsonField>> {
        var merged:Null<Array<JsonField>> = null;
        for (layer in layers) {
            if (!has(layer, "package")) continue;
            final raw = field(layer, "package");
            if (isNull(raw)) {
                merged = null;
                continue;
            }
            final pkgWhere = '$where: package';
            final pkgFields = fieldsOf(raw, pkgWhere);
            checkFields(pkgFields, PACKAGE_FIELDS, pkgWhere);
            if (merged == null) merged = [];
            for (item in pkgFields) {
                if (isNull(item.value)) {
                    removeJsonField(merged, item.name);
                } else {
                    setJsonField(merged, item.name, item.value);
                }
            }
        }
        if (merged != null && merged.length == 0) return null;
        return merged;
    }

    static function mergeLayerSourceRoots(layers:Array<Array<JsonField>>, where:String):Array<String> {
        var layerRoots:Array<String> = [];
        for (layer in layers) {
            if (!has(layer, "sourceRoots")) continue;
            final raw = field(layer, "sourceRoots");
            if (isNull(raw)) {
                layerRoots = [];
                continue;
            }
            appendUnique(layerRoots, strings(layer, "sourceRoots", where));
        }
        return layerRoots;
    }

    static function mergeBundleHaxeArgs(layers:Array<Array<JsonField>>, where:String):Array<String> {
        var out:Array<String> = [];
        for (layer in layers) {
            if (!has(layer, "haxeArgs")) continue;
            final raw = field(layer, "haxeArgs");
            if (isNull(raw)) {
                out = [];
                continue;
            }
            for (arg in strings(layer, "haxeArgs", where)) out.push(arg);
        }
        return out;
    }

    static function emptyJson():JsonValue {
        return JObject([]);
    }

    static function readJson(text:String):JsonValue {
        var parsed:JsonValue = emptyJson();
        try {
            parsed = Json.read(stripComments(text));
        } catch (error:JsonException) {
            throw new DriverException(InvalidConfig('boring.json is not valid JSON: ${error.message}'));
        }
        return parsed;
    }

    public static function parse(text:String, projectPath:String, root:String):Project {
        final raw = readJson(text);
        final fields = fieldsOf(raw, "boring.json");
        checkFields(fields, PROJECT_FIELDS, "boring.json");
        final outRoot = requiredString(fields, "outRoot", "boring.json");
        final baseline = requiredString(fields, "baseline", "boring.json");
        final resultsDir = optionalString(fields, "resultsDir", "boring.json");
        final rootsFileValue = optionalString(fields, "rootsFile", "boring.json");
        final rootsFile = rootsFileValue == null ? "" : rootsFileValue + "";
        final projectHaxeArgs = strings(fields, "haxeArgs", "boring.json");
        if (!has(fields, "sourceRoots")) fail('boring.json: missing required field "sourceRoots" (an array of classpaths)');
        final sourceRoots = strings(fields, "sourceRoots", "boring.json");
        final sourceSets = parseSourceSets(fields);
        final rootsPolicy = parseRootsPolicy(fields);

        final projectDefinesLayer:Array<JsonField> = has(fields, "defines")
            ? [{name: "defines", value: field(fields, "defines")}]
            : [];
        final defaultFields:Array<JsonField> = has(fields, "defaults")
            ? fieldsOf(field(fields, "defaults"), 'boring.json: field "defaults"')
            : [];
        if (has(fields, "defaults")) checkFields(defaultFields, DEFAULT_BUNDLE_FIELDS, 'boring.json: defaults');

        final targetDefaultsMap = new Map<String, Array<JsonField>>();
        if (has(fields, "targetDefaults")) {
            final tdEntries = fieldsOf(field(fields, "targetDefaults"), 'boring.json: field "targetDefaults"');
            for (entry in tdEntries) {
                if (TARGETS.indexOf(entry.name) < 0) {
                    fail('boring.json: targetDefaults: unknown target "${entry.name}"; the accepted targets are ${TARGETS.join(", ")}');
                }
                final tdFields = fieldsOf(entry.value, 'boring.json: targetDefaults.${entry.name}');
                checkFields(tdFields, DEFAULT_BUNDLE_FIELDS, 'boring.json: targetDefaults.${entry.name}');
                targetDefaultsMap.set(entry.name, tdFields);
            }
        }

        if (!has(fields, "bundles")) fail('boring.json: missing required field "bundles" (a non-empty array)');
        final entries = array(field(fields, "bundles"), 'boring.json: field "bundles"');
        if (entries.length == 0) fail('boring.json: field "bundles" must hold at least one bundle');
        final bundles:Array<BundleSpec> = [];
        final seen:Array<String> = [];
        for (entry in entries) {
            final values = fieldsOf(entry, "boring.json: bundle");
            checkFields(values, BUNDLE_FIELDS, "boring.json: bundle");
            final id = requiredString(values, "id", "boring.json: bundle");
            final target = requiredString(values, "target", "boring.json: bundle");
            final bundleWhere = 'boring.json: bundle "$id"';
            if (seen.indexOf(id) >= 0) fail('boring.json: duplicate bundle id "$id"');
            seen.push(id);
            if (TARGETS.indexOf(target) < 0) fail('$bundleWhere: field "target" must be one of ${TARGETS.join(", ")}');

            final targetDefaultFields:Array<JsonField> = targetDefaultsMap.exists(target)
                ? targetDefaultsMap.get(target)
                : [];
            final layers:Array<Array<JsonField>> = [defaultFields, targetDefaultFields, values];

            final precision = mergeNullableString(layers, "precision", bundleWhere);
            if (precision != null && precision + "" != "f32") {
                fail('$bundleWhere: field "precision" accepts f32 or absence (binary64)');
            }

            final testFlag = mergeNullableBool(layers, "test", bundleWhere);
            final hasTests = testFlag == null ? true : testFlag;

            final compareFlag = mergeNullableBool(layers, "compare", bundleWhere);
            final hasComparison = compareFlag == null ? hasTests : compareFlag;
            if (hasComparison && !hasTests) fail('$bundleWhere: compare=true requires test=true');

            final kmpFlag = mergeNullableBool(layers, "kmpPublication", bundleWhere);
            final kmpPublication = kmpFlag == null ? false : kmpFlag;
            failIf(hasNonNullField(layers, "kmpPublication") && target != "kotlin",
                '$bundleWhere: field "kmpPublication" is only valid on the kotlin target');
            failIf(kmpPublication && hasNonNullField(layers, "mavenPublication"),
                '$bundleWhere: kmpPublication and mavenPublication are mutually exclusive');

            var packageName = "";
            var packageVersion = "";
            var packageLicense = "";
            var packageNpmName = "";
            var packageCargoName = "";
            var packagePubName = "";
            var packageMavenName = "";
            var packageSwiftUrl = "";
            var packageSwiftPath = "";
            var packageMavenGroup = "";
            var packageArtifactStem:Null<String> = null;
            var packageShell:Null<String> = null;
            final packageFields = mergePackageFields(layers, bundleWhere);
            if (packageFields != null) {
                final packageWhere = '$bundleWhere: package';
                final baseName = requiredString(packageFields, "name", packageWhere);
                packageVersion = requiredString(packageFields, "version", packageWhere);
                if (has(packageFields, "license")) {
                    packageLicense = requiredString(packageFields, "license", packageWhere);
                    if (packageLicense == "") fail('$bundleWhere: package license must not be empty');
                }
                packageNpmName = packageOverride(packageFields, "npmName", packageWhere);
                packageCargoName = packageOverride(packageFields, "cargoName", packageWhere);
                packagePubName = packageOverride(packageFields, "pubName", packageWhere);
                packageMavenName = packageOverride(packageFields, "mavenName", packageWhere);
                packageSwiftUrl = packageOverride(packageFields, "swiftUrl", packageWhere);
                packageSwiftPath = packageOverride(packageFields, "swiftPath", packageWhere);
                packageMavenGroup = packageOverride(packageFields, "mavenGroup", packageWhere);
                if (has(packageFields, "artifactStem")) {
                    final stem = requiredString(packageFields, "artifactStem", packageWhere);
                    if (stem == "") fail('$packageWhere: field "artifactStem" must not be empty');
                    packageArtifactStem = stem;
                }
                if (has(packageFields, "shell")) {
                    final shell = requiredString(packageFields, "shell", packageWhere);
                    if (SHELL_VALUES.indexOf(shell) < 0) {
                        fail('$packageWhere: field "shell" must be one of ${SHELL_VALUES.join(", ")}');
                    }
                    packageShell = shell;
                }
                packageName = ecosystemName(target, baseName, packageNpmName, packageCargoName, packagePubName,
                    packageMavenName);
                failIf(packageName == "" || packageVersion == "", '$bundleWhere: package name and version must not be empty');
            }

            final dependsOn = parseDependsOnFromLayers(layers, id);
            final dependencyMode = parseDependencyModeFromLayers(layers, id);
            final dependencyPaths:Array<DependencyPath> = [];
            if (hasNonNullField(layers, "dependencyPaths")) {
                final pathsWhere = '$bundleWhere: dependencyPaths';
                var mergedPaths:Array<JsonField> = [];
                for (layer in layers) {
                    if (!has(layer, "dependencyPaths")) continue;
                    final rawPaths = field(layer, "dependencyPaths");
                    if (isNull(rawPaths)) {
                        mergedPaths = [];
                        continue;
                    }
                    for (p in fieldsOf(rawPaths, pathsWhere)) {
                        if (isNull(p.value)) removeJsonField(mergedPaths, p.name);
                        else setJsonField(mergedPaths, p.name, p.value);
                    }
                }
                for (p in mergedPaths) {
                    dependencyPaths.push(new DependencyPath(p.name, requiredValue(p.value, pathsWhere + ': "' + p.name + '" must be a string')));
                }
                for (dep in dependsOn) {
                    var found = false;
                    for (p in dependencyPaths) if (p.id == dep) found = true;
                    failIf(!found, '$bundleWhere: dependencyPaths has no entry for dependsOn "$dep"');
                }
            } else {
                failIf(dependencyMode == "path", '$bundleWhere: dependencyMode path needs dependencyPaths');
            }

            final buildOverride = mergeStep(layers, "build", bundleWhere);
            final runOverride = mergeStep(layers, "run", bundleWhere);
            for (variable in runOverride.env) {
                if (variable.key == "BORING_TEST_RESULTS") {
                    fail('$bundleWhere: run.env may not set BORING_TEST_RESULTS; the driver derives the results path');
                }
            }

            final bundleRootsValue = mergeNullableString(layers, "rootsFile", bundleWhere);
            final bundleRoots = bundleRootsValue == null ? "" : bundleRootsValue + "";
            final bundleHaxeArgs = mergeBundleHaxeArgs(layers, bundleWhere);

            if (isBrbrTarget(target)) {
                final effectiveRoots = bundleRoots != "" ? bundleRoots : rootsFile;
                if (effectiveRoots != "") {
                    fail('$bundleWhere: field "rootsFile" ("$effectiveRoots") is not allowed on brbr target "$target"; use "sourceSet" (and "sourceRoots" for classpaths) instead');
                }
                validateBrbrHaxeArgs(projectHaxeArgs, '$bundleWhere (from project haxeArgs)', target);
                validateBrbrHaxeArgs(bundleHaxeArgs, '$bundleWhere: haxeArgs', target);
            }

            final sourceSetValue = mergeNullableString(layers, "sourceSet", bundleWhere);
            final sourceSet = sourceSetValue == null ? "" : sourceSetValue + "";
            if (sourceSetValue != null) {
                if (sourceSet == "") fail('$bundleWhere: sourceSet must not be empty');
                var foundSet = false;
                for (set in sourceSets) if (set.name == sourceSet) foundSet = true;
                if (!foundSet) fail('$bundleWhere: unknown source set "$sourceSet"');
            }

            failIf(hasNonNullField(layers, "mavenPublication") && target != "kotlin",
                '$bundleWhere: field "mavenPublication" is only valid on the kotlin target');

            final defines = mergeDefines([projectDefinesLayer, defaultFields, targetDefaultFields, values], bundleWhere);
            final runtime = mergeRuntime(layers, bundleWhere);
            final swiftTestImport = mergeNullableString(layers, "swiftTestImport", bundleWhere);
            final emitOrigins = mergeNullableBool(layers, "emitOrigins", bundleWhere);

            final bundleSourceRoots:Array<String> = [];
            appendUnique(bundleSourceRoots, sourceRoots);
            appendUnique(bundleSourceRoots, mergeLayerSourceRoots(layers, bundleWhere));

            final bundle:BundleSpec = new BundleSpec(
                id, target, precision == null ? "" : precision + "",
                bundleHaxeArgs, bundleRoots, sourceSet,
                buildOverride, runOverride,
                packageName, packageVersion, packageLicense, packageNpmName, packageCargoName, packagePubName,
                packageMavenName, packageSwiftUrl, packageSwiftPath, packageMavenGroup, dependencyMode,
                dependencyPaths, hasTests, hasComparison,
                mergeCommand(layers, "afterGen", bundleWhere),
                mergeCommand(layers, "mavenPublication", bundleWhere),
                kmpPublication, dependsOn,
                defines, bundleSourceRoots, runtime, packageArtifactStem, packageShell,
                swiftTestImport, emitOrigins);
            bundles.push(bundle);
        }
        validateDependsOn(bundles);
        if (seen.indexOf(baseline) < 0) fail('boring.json: field "baseline" names "$baseline", which is not a bundle id in this file');
        for (bundle in bundles) if (bundle.id == baseline && !bundle.hasTests) fail('boring.json: baseline "$baseline" must have tests');
        for (bundle in bundles) if (bundle.id == baseline && !bundle.hasComparison) fail('boring.json: baseline "$baseline" must participate in compare');
        return new Project(projectPath, root, outRoot,
            resultsDir == null ? "out/test-results" : resultsDir, baseline, sourceRoots, sourceSets,
            rootsFile, projectHaxeArgs, bundles, rootsPolicy);
    }

    static function parseDependencyModeFromLayers(layers:Array<Array<JsonField>>, id:String):String {
        final raw = mergeNullableString(layers, "dependencyMode", 'boring.json: bundle "$id"');
        if (raw == null) return "registry";
        if (raw != "registry" && raw != "path" && raw != "workspace") {
            return failAndReturn('boring.json: bundle "$id": dependencyMode must be registry, path or workspace');
        }
        return raw;
    }

    static function parseDependsOnFromLayers(layers:Array<Array<JsonField>>, bundleId:String):Array<String> {
        final where = 'boring.json: bundle "$bundleId"';
        var out:Array<String> = [];
        for (layer in layers) {
            if (!has(layer, "dependsOn")) continue;
            final raw = field(layer, "dependsOn");
            if (isNull(raw)) {
                out = [];
                continue;
            }
            out = strings(layer, "dependsOn", where);
        }
        for (bundle in out) {
            if (bundle == "") fail('$where: dependsOn must not name an empty bundle');
            if (bundle == bundleId) fail('$where: dependsOn may not name the bundle itself');
            var occurrences = 0;
            for (other in out) if (other == bundle) occurrences += 1;
            if (occurrences > 1) fail('$where: dependsOn lists "$bundle" twice');
        }
        return out;
    }

    static function bundleById(bundles:Array<BundleSpec>, id:String):Null<BundleSpec> {
        for (bundle in bundles) if (bundle.id == id) return bundle;
        return null;
    }

    static function validateDependsOn(bundles:Array<BundleSpec>):Void {
        for (bundle in bundles) {
            for (dep in bundle.dependsOn) {
                final target = bundleById(bundles, dep);
                if (target == null) fail('boring.json: bundle "${bundle.id}": dependsOn names unknown bundle "$dep"');
                failIf(target.target != bundle.target, 'boring.json: bundle "${bundle.id}": dependsOn "$dep" has target "${target.target}", expected "${bundle.target}"');
                if (target.packageName == "") {
                    fail('boring.json: bundle "${bundle.id}": dependsOn "$dep" declares no package; a dependency must declare package.name so the reference uses its published name');
                }
            }
        }
        final done:Array<String> = [];
        for (bundle in bundles) visitDependency(bundle.id, bundles, done, []);
    }

    static function visitDependency(id:String, bundles:Array<BundleSpec>, done:Array<String>, chain:Array<String>):Void {
        if (done.indexOf(id) >= 0) return;
        if (chain.indexOf(id) >= 0) {
            final at = chain.indexOf(id);
            final cycle = chain.slice(at).concat([id]);
            fail('boring.json: bundle "$id": dependsOn forms a cycle ${cycle.join(" -> ")}');
        }
        chain.push(id);
        final bundle = bundleById(bundles, id);
        if (bundle != null) for (dep in bundle.dependsOn) visitDependency(dep, bundles, done, chain);
        chain.pop();
        done.push(id);
    }
}
