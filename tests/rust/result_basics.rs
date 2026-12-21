//! Native Rust `std::result::Result<T, E>` lowering verification for
//! `boring.ResultBasics` (Task B2a).

#[path = "../../reference/rust/gen/tests/tests/result_test_return_tests_support/boring/result_basics.rs"]
mod result_basics_gen;

use result_basics_gen::{LeafError, OuterError, ResultBasics};

fn i(v: i32) -> u32 {
    v.cast_unsigned()
}

#[test]
fn ok_err_construction_and_exhaustive_switch() {
    assert_eq!(
        ResultBasics::result_basics_validate_positive(7),
        Ok(7)
    );
    assert_eq!(
        ResultBasics::result_basics_validate_positive(i(-3)),
        Err(LeafError::NegativeInput { value: i(-3) })
    );
    assert_eq!(
        ResultBasics::result_basics_validate_positive(101),
        Err(LeafError::TooLarge { value: 101 })
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_validate_positive(7)).to_utf8_lossy(),
        "ok:7"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_validate_positive(i(-3))).to_utf8_lossy(),
        "neg:-3"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_validate_positive(101)).to_utf8_lossy(),
        "big:101"
    );
}

#[test]
fn same_domain_try_propagation() {
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_chain_same_domain(5)).to_utf8_lossy(),
        "ok:11"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_chain_same_domain(i(-2))).to_utf8_lossy(),
        "neg:-2"
    );
}

#[test]
fn cross_domain_try_map_propagation() {
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline(5)).to_utf8_lossy(),
        "ok:110"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline(0)).to_utf8_lossy(),
        "zero"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline(150)).to_utf8_lossy(),
        "leaf:big:150"
    );
    assert_eq!(
        ResultBasics::result_basics_outer_pipeline(150),
        Err(OuterError::Leaf {
            cause: LeafError::TooLarge { value: 150 }
        })
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline_closure(5)).to_utf8_lossy(),
        "ok:110"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline_closure(i(-3))).to_utf8_lossy(),
        "leaf:neg:-3"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline_ctor(5)).to_utf8_lossy(),
        "ok:110"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_outer_result(ResultBasics::result_basics_outer_pipeline_ctor(150)).to_utf8_lossy(),
        "leaf:big:150"
    );
}

#[test]
fn single_evaluation_try_macro() {
    let eval_ok = ResultBasics::result_basics_count_eval_try_(4);
    assert_eq!(ResultBasics::result_basics_describe_leaf_result(eval_ok.result).to_utf8_lossy(), "ok:5");
    assert_eq!(eval_ok.count, 1);

    let eval_err = ResultBasics::result_basics_count_eval_try_(i(-2));
    assert_eq!(ResultBasics::result_basics_describe_leaf_result(eval_err.result).to_utf8_lossy(), "neg:-2");
    assert_eq!(eval_err.count, 1);
}

#[test]
fn nested_try_calls_in_single_function() {
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_sum_nested(3, 4)).to_utf8_lossy(),
        "ok:11"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_sum_nested(i(-1), 4)).to_utf8_lossy(),
        "neg:-1"
    );
    assert_eq!(
        ResultBasics::result_basics_describe_leaf_result(ResultBasics::result_basics_sum_nested(3, 200)).to_utf8_lossy(),
        "big:200"
    );
}

#[test]
fn stored_and_escaping_results() {
    let batch: Vec<Result<u32, LeafError>> = ResultBasics::result_basics_collect_batch(&[2, i(-5), 105]);
    assert_eq!(batch.len(), 3);
    assert_eq!(ResultBasics::result_basics_describe_leaf_result(batch[0].clone()).to_utf8_lossy(), "ok:2");
    assert_eq!(ResultBasics::result_basics_describe_leaf_result(batch[1].clone()).to_utf8_lossy(), "neg:-5");
    assert_eq!(ResultBasics::result_basics_describe_leaf_result(batch[2].clone()).to_utf8_lossy(), "big:105");
    assert_eq!(ResultBasics::result_basics_local_stored_result(9), 9);
    assert_eq!(ResultBasics::result_basics_local_stored_result(i(-4)), i(-1));
    assert_eq!(ResultBasics::result_basics_local_stored_result(101), i(-2));
}
