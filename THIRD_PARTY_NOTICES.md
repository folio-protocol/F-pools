# Third-party notices

The FPools code in this repository is © Folio Markets Inc. and is covered by the
restrictive [LICENSE](LICENSE). The components below are third-party and keep
their own licenses.

## uniswapfoundation/v4-template (MIT)

The Foundry project layout, `Makefile`, and scaffolding under `v4-template/`
started from [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template).
Its MIT license notice is reproduced here as required:

```text
MIT License

Copyright (c) 2023 saucepoint

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Dependencies in `v4-template/lib/`

`forge-std`, `uniswap-hooks` (OpenZeppelin) and its nested dependencies
(Uniswap v4-core / v4-periphery, Permit2, OpenZeppelin Contracts), and
`hookmate`. See each directory's own LICENSE file.

## Agent skills

`.cursor/skills/` and `.agents/` hold third-party AI-agent skill files
(Uniswap, Chainlink). They are not part of the protocol and keep their
upstream licenses.
