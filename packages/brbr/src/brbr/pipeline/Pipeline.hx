package brbr.pipeline;

import bir.BirVerify;
import bir.IrModule.IrProgram;
import brbr.ir.IrView;

/**
 * Policy/pass function executed sequentially before backend emission.
 * Replaces Reflaxe BaseCompiler and Context.onAfterTyping hooks.
 */
typedef PipelinePass = {
	name:String,
	run:(IrView, CompileContext)->Void
}

/**
 * Target backend function generating `(path -> content)` entries into EmitSink.
 */
typedef TargetBackend = {
	name:String,
	emit:(IrView, CompileContext, EmitSink)->Void
}

/**
 * Result summary of a single sequential Pipeline.run() execution.
 */
typedef PipelineResult = {
	ok:Bool,
	emittedCount:Int,
	flushedCount:Int,
	errorCount:Int,
	warningCount:Int,
	executedPasses:Array<String>,
	failureReason:String
}

/**
 * Static sequential compiler pipeline runner replacing Reflaxe BaseCompiler
 * and Context.onAfterTyping / onAfterGenerate callback hooks.
 *
 * Execution order:
 *   1. Verify `bir.IrProgram` via `bir.BirVerify.verifyProgram`
 *   2. Construct read-only `IrView`
 *   3. Execute each `PipelinePass` in declaration order (stopping on fatal)
 *   4. Invoke `TargetBackend.emit` writing into `EmitSink`
 *   5. Optionally flush `EmitSink` to disk via `brbr.host.HostIo`
 */
class Pipeline {
	public static function run(
		program:IrProgram,
		ctx:CompileContext,
		passes:Array<PipelinePass>,
		backend:TargetBackend,
		writeToDisk:Bool
	):PipelineResult {
		var executed:Array<String> = [];
		var sink = new EmitSink();

		switch (BirVerify.verifyProgram(program)) {
			case Err(msg):
				ctx.fatalError("IR verification failed: " + msg);
				return buildResult(false, sink, 0, ctx, executed, "IR verification failed: " + msg);
			case Ok(_):
		}

		var view = new IrView(program);

		var i = 0;
		while (i < passes.length) {
			var pass = passes[i];
			executed.push(pass.name);
			pass.run(view, ctx);
			if (ctx.hasFatal || ctx.hasErrors()) {
				return buildResult(false, sink, 0, ctx, executed, "aborted after pass " + pass.name);
			}
			i = i + 1;
		}

		backend.emit(view, ctx, sink);
		if (ctx.hasFatal || ctx.hasErrors()) {
			return buildResult(false, sink, 0, ctx, executed, "aborted during backend " + backend.name);
		}

		var flushed = 0;
		if (writeToDisk) {
			switch (sink.flushToDisk(ctx.target.outDir)) {
				case Err(msg):
					ctx.fatalError("HostIo flush failed: " + msg);
					return buildResult(false, sink, 0, ctx, executed, "HostIo flush failed: " + msg);
				case Ok(n):
					flushed = n;
			}
		}

		return buildResult(true, sink, flushed, ctx, executed, "");
	}

	/** Convenience overload returning the populated EmitSink for inspection/tests. */
	public static function runToSink(
		program:IrProgram,
		ctx:CompileContext,
		passes:Array<PipelinePass>,
		backend:TargetBackend,
		sink:EmitSink
	):PipelineResult {
		var executed:Array<String> = [];

		switch (BirVerify.verifyProgram(program)) {
			case Err(msg):
				ctx.fatalError("IR verification failed: " + msg);
				return buildResult(false, sink, 0, ctx, executed, "IR verification failed: " + msg);
			case Ok(_):
		}

		var view = new IrView(program);

		var i = 0;
		while (i < passes.length) {
			var pass = passes[i];
			executed.push(pass.name);
			pass.run(view, ctx);
			if (ctx.hasFatal || ctx.hasErrors()) {
				return buildResult(false, sink, 0, ctx, executed, "aborted after pass " + pass.name);
			}
			i = i + 1;
		}

		backend.emit(view, ctx, sink);
		if (ctx.hasFatal || ctx.hasErrors()) {
			return buildResult(false, sink, 0, ctx, executed, "aborted during backend " + backend.name);
		}

		return buildResult(true, sink, 0, ctx, executed, "");
	}

	static function buildResult(
		ok:Bool,
		sink:EmitSink,
		flushed:Int,
		ctx:CompileContext,
		executed:Array<String>,
		reason:String
	):PipelineResult {
		return {
			ok: ok,
			emittedCount: sink.count(),
			flushedCount: flushed,
			errorCount: ctx.countLevel(DLError) + ctx.countLevel(DLFatal),
			warningCount: ctx.countLevel(DLWarning),
			executedPasses: executed,
			failureReason: reason
		};
	}
}
