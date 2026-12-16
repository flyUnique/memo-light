'use strict';
const { run } = require('./runtime');
run(worker, (path, imports) => WXWebAssembly.instantiate(path, imports));
