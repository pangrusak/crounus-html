
const wabtmod = require('C:/Users/sriha.ranimwk/AppData/Roaming/npm/node_modules/wabt');
(async () => {
  const wabt = await wabtmod();
  const fs = require('fs');
  const wat = fs.readFileSync(process.argv[2], 'utf8');
  const mod = wabt.parseWat(process.argv[2], wat, {threads:true, exceptions:true, simd:true, bulk_memory:true, reference_types:true, multi_value:true, tail_call:true, sign_extension:true, mutable_globals:true, sat_float_to_int:true, annotations:true, code_metadata:true, gc:true, memory64:true, multi_memory:true, extended_const:true, relaxed_simd:true});
  const bin = mod.toBinary({log:false, write_debug_names:false});
  fs.writeFileSync(process.argv[3], Buffer.from(bin.buffer));
  mod.destroy();
  console.log('ok', bin.buffer.length);
})().catch(e=>{console.error(e.message||String(e)); process.exit(1);});
