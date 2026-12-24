package brbr.pipeline;

import brbr.tast.CoreAst.TTarget;

/**
 * Single authoritative routing entry for an emitted module.
 *
 * `outputRelPath` is the path written by `EmitSink` relative to
 * `EmitPlan.rootOutDir`. `canonicalAbsPath` is computed once by
 * `ModulePathResolver.canonicalize(rootOutDir, outputRelPath)` and serves as
 * the sole input to `ModulePathResolver.relativeImport`, eliminating depth
 * drift between disk output paths and relative import bases (F-07).
 */
typedef ModuleRoute = {
	moduleName:String,
	isTest:Bool,
	isTestSupport:Bool,
	outputRelPath:String,
	canonicalAbsPath:String
}

/**
 * Unified module emission plan for a single target compilation.
 *
 * Holds the authoritative `enableTestPartition` flag so test-unit closure
 * reclassification runs strictly when partitioning is requested (F-08).
 */
typedef EmitPlan = {
	target:TTarget,
	rootOutDir:String,
	testOutDir:Null<String>,
	enableTestPartition:Bool,
	routes:Array<ModuleRoute>
}

/**
 * Dependency adjacency entry consumed by `EmitPlanBuilder.applyTestUnitClosure`.
 */
typedef ModuleDepEntry = {
	moduleName:String,
	deps:Array<String>
}

/**
 * Builder and deterministic query helpers for `EmitPlan`.
 *
 * Enforces unique `ModuleRoute` per `moduleName`, gates `applyTestUnitClosure`
 * behind `enableTestPartition == true`, and emits routes sorted
 * lexicographically by `moduleName`.
 *
 * Boring self-hosting safe: zero `Dynamic`, zero `Reflect.`, zero `Type.`,
 * zero `haxe.ds.Map`, zero `EReg`, zero `Array.shift()`.
 */
class EmitPlanBuilder {
	public final target:TTarget;
	public final rootOutDir:String;
	public final testOutDir:Null<String>;
	public final enableTestPartition:Bool;
	final routes:Array<ModuleRoute>;

	public function new(target:TTarget, rootOutDir:String, testOutDir:Null<String>, enableTestPartition:Bool) {
		this.target = target;
		this.rootOutDir = ModulePathResolver.normalizePath(rootOutDir);
		this.testOutDir = (testOutDir != null && testOutDir.length > 0)
			? ModulePathResolver.normalizePath(testOutDir)
			: null;
		this.enableTestPartition = enableTestPartition;
		this.routes = [];
	}

	/**
	 * Registers a unique `ModuleRoute` for `moduleName`.
	 *
	 * Computes `outputRelPath` in normalized POSIX form and derives
	 * `canonicalAbsPath` strictly from `ModulePathResolver.canonicalize`.
	 */
	public function addRoute(moduleName:String, isTest:Bool, isTestSupport:Bool, outputRelPath:String):ModuleRoute {
		if (moduleName.length == 0) {
			throw "EmitPlanBuilder: moduleName must not be empty";
		}
		var i = 0;
		while (i < routes.length) {
			if (routes[i].moduleName == moduleName) {
				throw "EmitPlanBuilder: duplicate route for module " + moduleName;
			}
			i = i + 1;
		}
		var normRel = ModulePathResolver.normalizePath(outputRelPath);
		var canonical = ModulePathResolver.canonicalize(rootOutDir, normRel);
		var route:ModuleRoute = {
			moduleName: moduleName,
			isTest: isTest,
			isTestSupport: isTestSupport,
			outputRelPath: normRel,
			canonicalAbsPath: canonical
		};
		routes.push(route);
		return route;
	}

	/**
	 * Convenience helper for registering a non-test-support module route.
	 */
	public function addModule(moduleName:String, isTest:Bool, outputRelPath:String):ModuleRoute {
		return addRoute(moduleName, isTest, false, outputRelPath);
	}

	/**
	 * Reclassifies non-test modules reachable only from test roots as
	 * `isTestSupport = true` and remaps their route paths via `testRelPathFor`.
	 *
	 * Strictly gated on `enableTestPartition == true` (fixes F-08).
	 */
	public function applyTestUnitClosure(
		deps:Array<ModuleDepEntry>,
		mainOnlyModules:Array<String>,
		testRelPathFor:String->String
	):Void {
		if (!enableTestPartition) {
			return;
		}

		var testRoots:Array<String> = [];
		var i = 0;
		while (i < routes.length) {
			var r = routes[i];
			if (r.isTest || r.isTestSupport) {
				testRoots.push(r.moduleName);
			}
			i = i + 1;
		}
		if (testRoots.length == 0) {
			return;
		}

		var testReachable = computeReachable(testRoots, deps);

		var mainRoots:Array<String> = [];
		var j = 0;
		while (j < routes.length) {
			var r = routes[j];
			if (!r.isTest && !r.isTestSupport) {
				if (containsString(mainOnlyModules, r.moduleName) || !containsString(testReachable, r.moduleName)) {
					mainRoots.push(r.moduleName);
				}
			}
			j = j + 1;
		}
		var mainClosure = computeReachable(mainRoots, deps);

		var k = 0;
		while (k < routes.length) {
			var r = routes[k];
			if (!r.isTest && !r.isTestSupport
				&& containsString(testReachable, r.moduleName)
				&& !containsString(mainClosure, r.moduleName)) {
				var newRel = ModulePathResolver.normalizePath(testRelPathFor(r.moduleName));
				r.isTestSupport = true;
				r.outputRelPath = newRel;
				r.canonicalAbsPath = ModulePathResolver.canonicalize(rootOutDir, newRel);
			}
			k = k + 1;
		}
	}

	/**
	 * Produces the finalized `EmitPlan` with routes sorted lexicographically
	 * by `moduleName`.
	 */
	public function build():EmitPlan {
		var sorted = copyRoutes(routes);
		sortRoutesByName(sorted);
		return {
			target: target,
			rootOutDir: rootOutDir,
			testOutDir: testOutDir,
			enableTestPartition: enableTestPartition,
			routes: sorted
		};
	}

	/**
	 * Looks up the route for `moduleName` in `plan`, or returns `null` if
	 * absent. Uses binary search on sorted plans built by `EmitPlanBuilder`.
	 */
	public static function routeFor(plan:EmitPlan, moduleName:String):Null<ModuleRoute> {
		var routes = plan.routes;
		var lo = 0;
		var hi = routes.length - 1;
		while (lo <= hi) {
			var mid = lo + ((hi - lo) >> 1);
			var cur = routes[mid].moduleName;
			if (cur == moduleName) {
				return routes[mid];
			}
			if (cur < moduleName) {
				lo = mid + 1;
			} else {
				hi = mid - 1;
			}
		}
		// Fallback linear scan if a caller supplied an unsorted EmitPlan manually.
		var i = 0;
		while (i < routes.length) {
			if (routes[i].moduleName == moduleName) {
				return routes[i];
			}
			i = i + 1;
		}
		return null;
	}

	/**
	 * Returns a copy of `plan.routes` sorted lexicographically by `moduleName`.
	 */
	public static function sortedRoutes(plan:EmitPlan):Array<ModuleRoute> {
		var out = copyRoutes(plan.routes);
		sortRoutesByName(out);
		return out;
	}

	static function computeReachable(roots:Array<String>, depEntries:Array<ModuleDepEntry>):Array<String> {
		var visited:Array<String> = [];
		var queue:Array<String> = [];
		var i = 0;
		while (i < roots.length) {
			var root = roots[i];
			if (!containsString(visited, root)) {
				visited.push(root);
				queue.push(root);
			}
			i = i + 1;
		}
		var head = 0;
		while (head < queue.length) {
			var cur = queue[head];
			head = head + 1;
			var deps = depsOf(cur, depEntries);
			if (deps == null) {
				continue;
			}
			var j = 0;
			while (j < deps.length) {
				var d = deps[j];
				if (!containsString(visited, d)) {
					visited.push(d);
					queue.push(d);
				}
				j = j + 1;
			}
		}
		return visited;
	}

	static function depsOf(moduleName:String, depEntries:Array<ModuleDepEntry>):Null<Array<String>> {
		var i = 0;
		while (i < depEntries.length) {
			if (depEntries[i].moduleName == moduleName) {
				return depEntries[i].deps;
			}
			i = i + 1;
		}
		return null;
	}

	static function containsString(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function copyRoutes(items:Array<ModuleRoute>):Array<ModuleRoute> {
		var out:Array<ModuleRoute> = [];
		var i = 0;
		while (i < items.length) {
			var r = items[i];
			out.push({
				moduleName: r.moduleName,
				isTest: r.isTest,
				isTestSupport: r.isTestSupport,
				outputRelPath: r.outputRelPath,
				canonicalAbsPath: r.canonicalAbsPath
			});
			i = i + 1;
		}
		return out;
	}

	static function sortRoutesByName(items:Array<ModuleRoute>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].moduleName > cur.moduleName) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}
