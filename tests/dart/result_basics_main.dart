import '../../reference/dart/gen/lib/boring/result_basics.dart' as rb;
import '../../reference/dart/gen/lib/runtime.dart' as runtime;

int _checks = 0;

void _expect(bool condition, String label) {
  _checks += 1;
  if (!condition) {
    throw StateError('FAIL: $label');
  }
}

void main() {
  // 1. Ok/Err & zero-allocation raw int return
  final okVal = rb.validatePositive(5);
  _expect(okVal is int, 'validatePositive returns raw int');
  _expect(okVal == 5, 'validatePositive(5) == 5');
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.validatePositive(5))) == 'ok:5',
    'describeLeafResult ok:5',
  );
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.validatePositive(-3))) == 'neg:-3',
    'describeLeafResult neg:-3',
  );
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.validatePositive(101))) == 'big:101',
    'describeLeafResult big:101',
  );

  // 2. Same-domain propagate propagation
  _expect(rb.doublePositive(4) == 8, 'doublePositive(4) == 8');
  _expect(rb.chainSameDomain(4) == 9, 'chainSameDomain(4) == 9');
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.chainSameDomain(-2))) == 'neg:-2',
    'chainSameDomain(-2) neg:-2',
  );

  // 3. Cross-domain propagateWith (static, closure, ctor)
  _expect(rb.outerPipeline(4) == 90, 'outerPipeline(4) == 90');
  _expect(rb.outerPipelineClosure(4) == 90, 'outerPipelineClosure(4) == 90');
  _expect(rb.outerPipelineCtor(4) == 90, 'outerPipelineCtor(4) == 90');
  _expect(
    rb.describeOuterResult(runtime.boringCapture<int, rb.OuterError>(() => rb.outerPipeline(0))) == 'zero',
    'outerPipeline(0) zero',
  );
  _expect(
    rb.describeOuterResult(runtime.boringCapture<int, rb.OuterError>(() => rb.outerPipeline(-3))) == 'leaf:neg:-3',
    'outerPipeline(-3) leaf:neg:-3',
  );
  _expect(
    rb.describeOuterResult(runtime.boringCapture<int, rb.OuterError>(() => rb.outerPipelineClosure(-3))) == 'leaf:neg:-3',
    'outerPipelineClosure(-3) leaf:neg:-3',
  );
  _expect(
    rb.describeOuterResult(runtime.boringCapture<int, rb.OuterError>(() => rb.outerPipelineCtor(150))) == 'leaf:big:150',
    'outerPipelineCtor(150) leaf:big:150',
  );

  // 4. Nested propagate
  _expect(rb.sumNested(3, 4) == 11, 'sumNested(3, 4) == 11');
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.sumNested(-1, 4))) == 'neg:-1',
    'sumNested(-1, 4) neg:-1',
  );
  _expect(
    rb.describeLeafResult(runtime.boringCapture<int, rb.LeafError>(() => rb.sumNested(3, -5))) == 'neg:-5',
    'sumNested(3, -5) neg:-5',
  );

  // 5. Single-eval guarantee
  final okEval = rb.countEvalTry_(10);
  _expect(okEval.count == 1, 'countEvalTry_(10) count == 1');
  _expect(okEval.result is runtime.BoringOk<int, rb.LeafError>, 'countEvalTry_(10) is BoringOk');
  _expect((okEval.result as runtime.BoringOk<int, rb.LeafError>).value == 11, 'countEvalTry_(10) value == 11');

  final errEval = rb.countEvalTry_(-4);
  _expect(errEval.count == 1, 'countEvalTry_(-4) count == 1');
  _expect(errEval.result is runtime.BoringErr<int, rb.LeafError>, 'countEvalTry_(-4) is BoringErr');
  _expect(
    (errEval.result as runtime.BoringErr<int, rb.LeafError>).error == rb.LeafErrorNegativeInput(-4),
    'countEvalTry_(-4) error == NegativeInput(-4)',
  );

  // 6. Stored / escaping Result
  final batch = rb.collectBatch([5, -3, 120, 0]);
  _expect(batch.length == 4, 'collectBatch length == 4');
  _expect(batch[0] is runtime.BoringOk<int, rb.LeafError> && (batch[0] as runtime.BoringOk<int, rb.LeafError>).value == 5, 'batch[0]');
  _expect(batch[1] is runtime.BoringErr<int, rb.LeafError> && (batch[1] as runtime.BoringErr<int, rb.LeafError>).error == rb.LeafErrorNegativeInput(-3), 'batch[1]');
  _expect(batch[2] is runtime.BoringErr<int, rb.LeafError> && (batch[2] as runtime.BoringErr<int, rb.LeafError>).error == rb.LeafErrorTooLarge(120), 'batch[2]');
  _expect(batch[3] is runtime.BoringOk<int, rb.LeafError> && (batch[3] as runtime.BoringOk<int, rb.LeafError>).value == 0, 'batch[3]');

  _expect(rb.localStoredResult(7) == 7, 'localStoredResult(7) == 7');
  _expect(rb.localStoredResult(-3) == -1, 'localStoredResult(-3) == -1');
  _expect(rb.localStoredResult(150) == -2, 'localStoredResult(150) == -2');

  // 7. BoringThrownErr origin, trail, and runtime stack capture toggle
  _expect(runtime.getBoringCaptureStack() == false, 'default boringCaptureStack is false');
  runtime.BoringThrownErr? leafErr;
  try {
    rb.validatePositive(-3);
  } on runtime.BoringThrownErr catch (ex) {
    leafErr = ex;
  }
  _expect(leafErr != null, 'validatePositive(-3) throws BoringThrownErr');
  _expect(leafErr!.origin.contains('ResultBasics.hx:'), 'leaf origin contains ResultBasics.hx:');
  _expect(leafErr.stack == null, 'leaf stack is null when toggle is false');
  _expect(leafErr.trail.isEmpty, 'leaf trail is empty');

  runtime.BoringThrownErr? stackErr;
  runtime.setBoringCaptureStack(true);
  try {
    rb.validatePositive(-3);
  } on runtime.BoringThrownErr catch (ex) {
    stackErr = ex;
  } finally {
    runtime.setBoringCaptureStack(false);
  }
  _expect(runtime.getBoringCaptureStack() == false, 'boringCaptureStack reset to false');
  _expect(stackErr != null && stackErr.stack != null, 'stack populated when toggle is true');

  runtime.BoringThrownErr? outerErr;
  try {
    rb.outerPipeline(-3);
  } on runtime.BoringThrownErr catch (ex) {
    outerErr = ex;
  }
  _expect(outerErr != null, 'outerPipeline(-3) throws BoringThrownErr');
  _expect(outerErr!.origin.contains('ResultBasics.hx:'), 'outer origin contains ResultBasics.hx:');
  _expect(outerErr.trail.isNotEmpty && outerErr.trail[0].contains('ResultBasics.hx:'), 'outer trail populated');
  _expect(outerErr.payload == rb.OuterErrorLeaf(rb.LeafErrorNegativeInput(-3)), 'outer payload wrapped');

  // 8. Non-BoringThrownErr Dart Error propagates untouched
  var sawStateError = false;
  try {
    runtime.boringCapture<int, rb.LeafError>(() {
      throw StateError('boom');
    });
  } on StateError catch (_) {
    sawStateError = true;
  }
  _expect(sawStateError, 'boringCapture rethrows StateError untouched');

  print('all $_checks dart result_basics checks passed');
}
