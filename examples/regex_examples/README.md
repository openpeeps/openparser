## Regex benchmark examples

OpenParser's regex engine is SIMD-accelerated and JIT compiled to native x86-64 code via DynASM. For unsupported patterns (captures, epsilon-cycle loops) or when built with `-d:noRegexJit`, it falls back to a Pike-style NFA simulator with shape-based fast paths and bitmap character-class lookup. All paths produce PCRE-style (leftmost-first) match results.

Run with `clue build` (or `nimble`, `nim c`) (+ `-d:release` for benchmarks):

```
clue build examples/regex_examples/benchmark_regex.nim --release
./benchmark_regex example.h
```

Benchmarking the following regex engines:
- [openparser](https://github.com/openpeeps/openparser)
- [nitely's regex](https://github.com/nitely/nim-regex)
- [reni regex](https://github.com/fox0430/reni)
- [std/regex PCRE](https://nim-lang.org/docs/re.html)

```
  Pattern                                  openparser        nitely          reni            stdlib(PCRE)
  [a-zA-Z_]\w*                          *54.1   ms 284.3  MB/s     1273.9 ms 12.1   MB/s     157.7  ms 97.5   MB/s     55.6   ms 276.7  MB/s
  [A-Z_][A-Z0-9_]{2,}                    37.7   ms 408.2  MB/s     567.2  ms 27.1   MB/s     130.1  ms 118.2  MB/s    *24.2   ms 635.0  MB/s
  typedef\s+\w+\s+\w+                    7.1    ms 2177.1 MB/s     21.9   ms 701.0  MB/s     43.1   ms 356.7  MB/s    *5.9    ms 2600.7 MB/s
  struct\s+[a-zA-Z_]\w*                 *5.5    ms 2782.8 MB/s     40.4   ms 380.9  MB/s     29.9   ms 515.0  MB/s     7.9    ms 1956.4 MB/s
  enum\s+[a-zA-Z_]\w*                   *9.2    ms 1669.0 MB/s     22.4   ms 686.1  MB/s     60.8   ms 253.2  MB/s     9.3    ms 1655.6 MB/s
  (unsigned|signed)\s+\w+               *5.3    ms 2913.5 MB/s     562.6  ms 27.3   MB/s     60.4   ms 254.5  MB/s     8.1    ms 1889.9 MB/s
  [a-zA-Z_]\w*\s*\([^)]*\)              *19.6   ms 786.0  MB/s     982.0  ms 15.7   MB/s     97.2   ms 158.3  MB/s     52.5   ms 292.9  MB/s
  \w+\s+\w+\s*\([^)]*\);                 29.0   ms 530.4  MB/s     424.9  ms 36.2   MB/s     45.1   ms 341.3  MB/s    *16.6   ms 924.9  MB/s
  #define\s+\w+                         *5.4    ms 2862.6 MB/s     190.6  ms 80.7   MB/s     14.2   ms 1087.1 MB/s     9.8    ms 1571.0 MB/s
  "#include\s*[<\"][^>\"]+[>\"]"         1.3    ms 11531.8MB/s     7.7    ms 1998.6 MB/s    *0.8    ms 18968.5MB/s     5.4    ms 2838.8 MB/s
  #ifdef\s+\w+|#ifndef\s+\w+            *1.5    ms 9976.3 MB/s     421.6  ms 36.5   MB/s     6.3    ms 2455.1 MB/s     8.2    ms 1870.1 MB/s
  0[xX][0-9a-fA-F]+                     *2.3    ms 6585.4 MB/s     22.8   ms 674.1  MB/s     6.5    ms 2350.8 MB/s     2.6    ms 5896.3 MB/s
  \d+[uUlL]*                            *7.6    ms 2035.9 MB/s     367.7  ms 41.8   MB/s     43.6   ms 353.1  MB/s     13.0   ms 1186.4 MB/s
  "[^"]*"                                1.1    ms 14023.2MB/s     8.5    ms 1803.0 MB/s     1.2    ms 12734.6MB/s    *1.1    ms 14126.2MB/s
  //[^\n]*                               1.6    ms 9391.6 MB/s     8.0    ms 1924.4 MB/s     2.1    ms 7294.2 MB/s    *1.1    ms 14061.6MB/s
  /\*[^*]*\*+([^/*][^*]*\*+)*/           2.7    ms 5770.2 MB/s     50.6   ms 303.9  MB/s     7.1    ms 2168.5 MB/s    *2.2    ms 6992.5 MB/s
  \w+\s*\*+\s*\w+                       *13.3   ms 1156.1 MB/s     797.1  ms 19.3   MB/s     62.3   ms 247.0  MB/s     18.7   ms 823.0  MB/s
  const\s+\w+\s*\*                      *3.4    ms 4566.2 MB/s     11.2   ms 1375.6 MB/s     12.4   ms 1242.9 MB/s     9.0    ms 1716.1 MB/s
  ^#                                     0.0    ms 3845856.0MB/s   4.6    ms 3314.0 MB/s     8.0    ms 1931.6 MB/s    *0.0    ms 7691712.0MB/s
  ;\s*$                                 *2.8    ms 5539.6 MB/s     76.4   ms 201.3  MB/s     36.9   ms 416.8  MB/s     3.6    ms 4272.0 MB/s
  \b[A-Z][a-z]+\b                        418.1  ms 36.8   MB/s     983.0  ms 15.6   MB/s     193.0  ms 79.7   MB/s    *29.3   ms 525.4  MB/s
  \b\w+_\w+\b                            388.9  ms 39.6   MB/s     1403.5 ms 11.0   MB/s     49.7   ms 309.6  MB/s    *39.1   ms 393.8  MB/s
  \b(int|void|char|static|extern)\b      449.4  ms 34.2   MB/s     2110.8 ms 7.3    MB/s     148.9  ms 103.3  MB/s    *39.8   ms 386.3  MB/s
  (?:static|inline|extern)\s+            113.0  ms 136.1  MB/s     718.1  ms 21.4   MB/s     139.5  ms 110.3  MB/s    *11.2   ms 1376.7 MB/s
  (unsigned|signed|const|volatile)\...   46.0   ms 334.4  MB/s     900.0  ms 17.1   MB/s     84.6   ms 181.8  MB/s    *14.4   ms 1068.1 MB/s
  (\w+\s+){1,3}\w+                       388.7  ms 39.6   MB/s     1122.9 ms 13.7   MB/s     287.8  ms 53.4   MB/s    *80.2   ms 191.9  MB/s
  ".*?"                                  1.8    ms 8618.2 MB/s     7.7    ms 1991.6 MB/s     2.7    ms 5776.7 MB/s    *1.3    ms 11788.1MB/s
  \(.*?\)                                26.8   ms 574.5  MB/s     380.1  ms 40.5   MB/s     115.0  ms 133.8  MB/s    *19.4   ms 792.7  MB/s
  '[^']*'                                4.1    ms 3714.0 MB/s     411.9  ms 37.3   MB/s     4.6    ms 3347.9 MB/s    *2.9    ms 5315.6 MB/s
  <[^>]+>                                1.5    ms 10174.2MB/s     1.5    ms 10127.3MB/s    *0.7    ms 21044.4MB/s     1.1    ms 13846.5MB/s
  \w{4,}                                 54.5   ms 282.3  MB/s     1081.9 ms 14.2   MB/s     113.5  ms 135.5  MB/s    *49.7   ms 309.4  MB/s
  \b\d{2,4}\b                            249.3  ms 61.7   MB/s     354.3  ms 43.4   MB/s     26.8   ms 573.1  MB/s    *9.5    ms 1620.7 MB/s
  [0-9a-fA-F]{8,}                        250.7  ms 61.4   MB/s     657.3  ms 23.4   MB/s     146.4  ms 105.1  MB/s    *26.8   ms 574.2  MB/s
  \b\d+\.\d+\b                           256.0  ms 60.1   MB/s    *0.5    ms 28278.4MB/s     0.6    ms 25854.5MB/s     9.6    ms 1602.8 MB/s
  \S+                                    76.8   ms 200.3  MB/s     1065.9 ms 14.4   MB/s     107.9  ms 142.5  MB/s    *50.0   ms 307.5  MB/s
  \.[a-zA-Z_]\w*                         0.9    ms 17304.2MB/s     0.7    ms 21395.6MB/s    *0.4    ms 35042.0MB/s     0.8    ms 18270.1MB/s
  \w+\s*=\s*\d+                         *1.6    ms 9374.4 MB/s     30.0   ms 513.4  MB/s     3.4    ms 4531.2 MB/s     14.5   ms 1058.4 MB/s
  \b\w+(?=\()                            228.1  ms 67.4   MB/s     2597.4 ms 5.9    MB/s    *27.2   ms 565.5  MB/s     29.4   ms 522.8  MB/s
  (?i)typedef\s+\w+                      240.8  ms 63.9   MB/s     340.7  ms 45.2   MB/s     77.5   ms 198.5  MB/s    *5.9    ms 2588.5 MB/s
  zzqq_notfound_\w+                     *0.9    ms 16849.3MB/s     7.6    ms 2016.4 MB/s     2.0    ms 7777.3 MB/s     2.9    ms 5352.6 MB/s
  namespace\s+\w+                       *5.2    ms 2941.4 MB/s     12.1   ms 1274.7 MB/s     29.2   ms 527.4  MB/s     5.5    ms 2820.6 MB/s

* = fastest engine for this pattern
```

Gist with full results: https://gist.github.com/georgelemon/94bf5d8a89a25252f6f3ce52458f1534