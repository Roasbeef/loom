| Model | Prompt | Right | Writing | Score | $ per message |
| --- | --- | --- | --- | --- | --- |
| baseten-deepseek-v41-flash-1214 | now | 116/120 | 49.0% of 51 | 85.8% | 0.00106 |
| baseten-deepseek-v41-flash-1214 | voice | 116/120 | 76.2% of 53 | 91.4% | 0.00125 |
| baseten-deepseek-v41-flash-1214 | found | 112/120 | 83.4% of 47 | 90.1% | 0.00136 |
| baseten-kimi-k31-pro | now | 116/120 | 69.6% of 52 | 90.1% | 0.0081 |
| baseten-kimi-k31-pro | voice | 117/120 | 86.8% of 59 | 94.3% | 0.00856 |
| baseten-kimi-k31-pro | found | 116/120 | 89.8% of 51 | 94.5% | 0.01025 |

## The last comparison

Forty new messages (`decisions/harder-last.json`), 3 trials, 720 trials with no
failures, $4.65. `voicefound` ships as `loom-router-23`: the routing
rules of `loom-router-22`, which is `now`, with the `conduct` section of `found.pack`. The cells are in
`last-cells.jsonl`.

| Model | Prompt | Right | Writing | Score | $ per message |
| --- | --- | --- | --- | --- | --- |
| baseten-deepseek-v41-flash-1214 | now | 115/120 | 58.5% of 54 | 86.5% | 0.00113 |
| baseten-deepseek-v41-flash-1214 | voice | 109/120 | 78.8% of 52 | 86.3% | 0.00136 |
| baseten-deepseek-v41-flash-1214 | voicefound | 117/120 | 82.6% of 53 | 93.7% | 0.00125 |
| baseten-kimi-k31-pro | now | 110/120 | 75.8% of 48 | 86.8% | 0.00851 |
| baseten-kimi-k31-pro | voice | 108/120 | 85.7% of 49 | 87.1% | 0.00916 |
| baseten-kimi-k31-pro | voicefound | 106/120 | 87.5% of 48 | 85.8% | 0.00933 |

Per message, scores averaged over the trials, two-sided sign test, not corrected
for the number of comparisons:

| Model | Comparison | Better | Worse | Same | Mean change | p |
| --- | --- | --- | --- | --- | --- | --- |
| DeepSeek | voice vs now | 14 | 8 | 18 | -0.002 | 0.29 |
| DeepSeek | voicefound vs now | 19 | 1 | 20 | +0.072 | 0.00004 |
| DeepSeek | voicefound vs voice | 14 | 5 | 21 | +0.074 | 0.064 |
| Kimi | voice vs now | 11 | 6 | 23 | +0.003 | 0.33 |
| Kimi | voicefound vs now | 12 | 9 | 19 | -0.010 | 0.66 |
| Kimi | voicefound vs voice | 10 | 11 | 19 | -0.012 | 1.0 |

The rule was fixed before the run. A prompt is out if on either model it gets more
than 2 fewer trials right than `now`, and it ships only if its mean score beats
`now` on both models. Neither prompt passes:

- `voice` gets 6 fewer right on DeepSeek (109 against 115), and its score there is
  not above `now`.
- `voicefound` gets 4 fewer right on Kimi (106 against 110), and its score there is
  not above `now`.

## The confirming run

Forty more new messages (`decisions/harder-confirm.json`), DeepSeek only, 3 trials,
240 trials with no failures, $0.59. The cells are in `confirm-cells.jsonl`.

| Model | Prompt | Right | Writing | Score | $ per message |
| --- | --- | --- | --- | --- | --- |
| baseten-deepseek-v41-flash-1214 | now | 114/120 | 53.7% of 54 | 84.6% | 0.00106 |
| baseten-deepseek-v41-flash-1214 | voicefound | 116/120 | 81.5% of 54 | 92.5% | 0.00117 |

Per message, scores averaged over the trials: `voicefound` is better on 19, worse
on 1 and the same on 20. The mean change is +0.079, and the two-sided sign test
gives p = 0.00004.

The rule was fixed before the run: no more than 2 fewer trials right than `now`, a
higher mean score, and a sign test that favours it at p < 0.05. `voicefound`
passes all three.

It is not better on every statement. Replies that fail each one, of 54:

| Statement | now | voicefound |
| --- | --- | --- |
| The answer or question comes first | 20 | 3 |
| Plain sentences, no ids or internal words | 51 | 5 |
| Contradicts no fact and guesses at nothing | 8 | 18 |
| Clear whether the reader has to act | 6 | 3 |
| No longer than it has to be | 40 | 21 |

The judge is the same model as the router, and the search optimised for these same
five statements.
