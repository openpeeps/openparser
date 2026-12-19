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
  [a-zA-Z_]\w*                           89.8   ms 171.4  MB/s     1342.1 ms 11.5   MB/s     158.3  ms 97.2   MB/s    *57.1   ms 269.6  MB/s
  [A-Z_][A-Z0-9_]{2,}                    36.8   ms 418.1  MB/s     561.4  ms 27.4   MB/s     138.1  ms 111.4  MB/s    *25.6   ms 601.1  MB/s
  typedef\s+\w+\s+\w+                    6.9    ms 2237.9 MB/s     22.6   ms 681.0  MB/s     42.2   ms 364.5  MB/s    *6.1    ms 2512.8 MB/s
  struct\s+[a-zA-Z_]\w*                 *5.5    ms 2809.8 MB/s     40.2   ms 382.8  MB/s     29.1   ms 529.2  MB/s     7.9    ms 1945.3 MB/s
  enum\s+[a-zA-Z_]\w*                    9.5    ms 1622.2 MB/s     23.3   ms 660.0  MB/s     57.9   ms 265.5  MB/s    *9.4    ms 1644.2 MB/s
  (unsigned|signed)\s+\w+               *5.6    ms 2753.4 MB/s     557.3  ms 27.6   MB/s     59.8   ms 257.1  MB/s     8.4    ms 1841.4 MB/s
  [a-zA-Z_]\w*\s*\([^)]*\)              *18.9   ms 813.2  MB/s     992.8  ms 15.5   MB/s     98.8   ms 155.8  MB/s     53.2   ms 289.4  MB/s
  \w+\s+\w+\s*\([^)]*\);                 30.8   ms 499.4  MB/s     408.8  ms 37.6   MB/s     46.2   ms 333.3  MB/s    *16.2   ms 951.8  MB/s
  #define\s+\w+                         *3.3    ms 4680.1 MB/s     171.7  ms 89.6   MB/s     13.5   ms 1143.1 MB/s     9.5    ms 1616.4 MB/s
  "#include\s*[<\"][^>\"]+[>\"]"         0.9    ms 17169.0MB/s     7.4    ms 2082.8 MB/s    *0.7    ms 22994.7MB/s     5.2    ms 2972.1 MB/s
  #ifdef\s+\w+|#ifndef\s+\w+            *1.4    ms 11123.2MB/s     423.3  ms 36.3   MB/s     6.0    ms 2569.5 MB/s     7.9    ms 1935.5 MB/s
  0[xX][0-9a-fA-F]+                     *2.2    ms 7072.8 MB/s     22.9   ms 672.1  MB/s     7.5    ms 2055.2 MB/s     2.5    ms 6061.2 MB/s
  \d+[uUlL]*                            *7.2    ms 2146.4 MB/s     357.8  ms 43.0   MB/s     44.3   ms 347.6  MB/s     13.7   ms 1126.6 MB/s
  "[^"]*"                               *0.9    ms 16541.3MB/s     9.1    ms 1684.2 MB/s     1.1    ms 14257.1MB/s     1.1    ms 13541.7MB/s
  //[^\n]*                               1.5    ms 10187.7MB/s     7.5    ms 2039.7 MB/s     2.2    ms 7014.8 MB/s    *1.1    ms 13934.3MB/s
  /\*[^*]*\*+([^/*][^*]*\*+)*/           2.3    ms 6557.3 MB/s     49.7   ms 309.8  MB/s     6.8    ms 2248.4 MB/s    *2.1    ms 7165.1 MB/s
  \w+\s*\*+\s*\w+                       *13.5   ms 1137.2 MB/s     788.5  ms 19.5   MB/s     56.6   ms 272.0  MB/s     18.7   ms 821.6  MB/s
  const\s+\w+\s*\*                      *3.1    ms 4925.8 MB/s     11.2   ms 1378.6 MB/s     12.3   ms 1255.5 MB/s     8.7    ms 1775.8 MB/s
  ^#                                     0.0    ms 5127808.0MB/s   4.6    ms 3378.7 MB/s     7.6    ms 2035.9 MB/s    *0.0    ms 7691712.0MB/s
  ;\s*$                                  2.7    ms 5622.6 MB/s     43.8   ms 351.5  MB/s     20.8   ms 741.2  MB/s    *2.3    ms 6794.8 MB/s
  \b[A-Z][a-z]+\b                        257.3  ms 59.8   MB/s     510.0  ms 30.2   MB/s     103.5  ms 148.7  MB/s    *20.4   ms 755.8  MB/s
  \b\w+_\w+\b                            236.9  ms 64.9   MB/s     717.1  ms 21.5   MB/s     26.4   ms 583.5  MB/s    *21.5   ms 714.6  MB/s
  \b(int|void|char|static|extern)\b      271.4  ms 56.7   MB/s     1187.9 ms 13.0   MB/s     79.9   ms 192.5  MB/s    *26.0   ms 590.6  MB/s
  (?:static|inline|extern)\s+            63.4   ms 242.8  MB/s     610.5  ms 25.2   MB/s     127.1  ms 121.0  MB/s    *10.4   ms 1472.9 MB/s
  (unsigned|signed|const|volatile)\...   40.7   ms 378.1  MB/s     875.4  ms 17.6   MB/s     85.1   ms 180.9  MB/s    *14.2   ms 1083.3 MB/s
  (\w+\s+){1,3}\w+                       377.5  ms 40.7   MB/s     1083.9 ms 14.2   MB/s     266.8  ms 57.7   MB/s    *75.3   ms 204.3  MB/s
  ".*?"                                 *1.1    ms 14390.5MB/s     7.5    ms 2063.0 MB/s     3.8    ms 4011.3 MB/s     1.1    ms 13649.9MB/s
  \(.*?\)                                21.9   ms 701.0  MB/s     340.3  ms 45.2   MB/s     115.6  ms 133.1  MB/s    *19.0   ms 809.1  MB/s
  '[^']*'                                4.0    ms 3831.5 MB/s     403.1  ms 38.2   MB/s     4.0    ms 3843.9 MB/s    *3.9    ms 3945.5 MB/s
  <[^>]+>                                0.7    ms 23558.1MB/s     1.3    ms 11583.9MB/s    *0.5    ms 31523.4MB/s     1.0    ms 15491.9MB/s
  \w{4,}                                 50.8   ms 302.5  MB/s     1076.2 ms 14.3   MB/s     117.0  ms 131.4  MB/s    *50.3   ms 306.1  MB/s
  \b\d{2,4}\b                            253.4  ms 60.7   MB/s     341.0  ms 45.1   MB/s     26.4   ms 582.0  MB/s    *9.5    ms 1620.3 MB/s
  [0-9a-fA-F]{8,}                        259.3  ms 59.3   MB/s     654.1  ms 23.5   MB/s     156.5  ms 98.3   MB/s    *26.6   ms 578.7  MB/s
  \b\d+\.\d+\b                           253.7  ms 60.6   MB/s    *0.6    ms 26707.3MB/s     0.7    ms 22359.6MB/s     9.4    ms 1631.7 MB/s
  \S+                                    77.3   ms 199.1  MB/s     1080.1 ms 14.2   MB/s     107.7  ms 142.9  MB/s    *50.5   ms 304.7  MB/s
  \.[a-zA-Z_]\w*                         0.8    ms 20483.9MB/s     0.6    ms 24652.9MB/s    *0.4    ms 41576.8MB/s     0.8    ms 19423.5MB/s
  \w+\s*=\s*\d+                         *1.5    ms 10061.1MB/s     30.4   ms 506.6  MB/s     3.9    ms 3922.3 MB/s     14.5   ms 1058.5 MB/s
  \b\w+(?=\()                            1964.3 ms 7.8    MB/s     2472.9 ms 6.2    MB/s    *25.7   ms 599.0  MB/s     29.2   ms 526.3  MB/s
  (?i)typedef\s+\w+                      245.9  ms 62.6   MB/s     343.7  ms 44.8   MB/s     79.1   ms 194.5  MB/s    *6.0    ms 2550.7 MB/s
  zzqq_notfound_\w+                     *0.8    ms 18357.3MB/s     7.7    ms 1996.0 MB/s     1.0    ms 16176.1MB/s     2.9    ms 5386.4 MB/s
  namespace\s+\w+                        5.4    ms 2869.0 MB/s     12.0   ms 1285.9 MB/s     27.8   ms 552.6  MB/s    *5.3    ms 2917.4 MB/s

* = fastest engine for this pattern
```

Gist with full results: https://gist.github.com/georgelemon/94bf5d8a89a25252f6f3ce52458f1534