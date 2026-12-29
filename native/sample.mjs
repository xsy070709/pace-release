import fs from 'node:fs';
import vm from 'node:vm';
const read = name => fs.readFileSync('../design/mobile/'+name+'.js','utf8');
const a=read('app'),n=read('notes');
const code = a.slice(a.indexOf('const projectSeed'),a.indexOf('const holidays'))+
  'let seq=0;const isVisible=()=>true;'+a.slice(a.indexOf('const projects ='),a.indexOf('const proj ='))+
  'notes.notes='+n.slice(n.indexOf('{',n.indexOf('api.store.notes ??=')),n.indexOf('});',n.indexOf('api.store.notes ??='))+1)+';JSON.stringify({projects,data,notes,seq},null,2)';
fs.writeFileSync('test/fixtures/sample.json',vm.runInNewContext(code,{}));
