#if canImport(CryptoKit)
extension CompanionAgentArtifactFixture {
    static let tides = #"""
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <link rel="stylesheet" href="./styles.css"><script src="./app.js" defer></script></head>
    <body><main>
    <section class="coast">
    <header><span>◈ &nbsp; FIELD NOTES</span><span>OREGON &nbsp; / &nbsp; 02</span></header>
    <h1 id="station">Pacific Coast</h1><p>North Pacific &nbsp;·&nbsp; 45°12′ N &nbsp; 123°58′ W</p>
    <svg id="coastline" viewBox="0 0 440 186" role="img" aria-label="Sunset over the headland" xmlns="http://www.w3.org/2000/svg">
    <defs><linearGradient id="sea" x2="0" y2="1"><stop stop-color="#57b9c8"/><stop offset="1" stop-color="#0f5971"/></linearGradient>
    <linearGradient id="sun" x2="0" y2="1"><stop stop-color="#fff7d7"/><stop offset="1" stop-color="#ffae78"/></linearGradient></defs>
    <circle cx="298" cy="75" r="55" fill="url(#sun)"/>
    <g fill="none" stroke="#1c5062" stroke-width="1.7" stroke-linecap="round"><path d="M189 25q7 -2 11 5q3 -7 12 -7M158 39q6 0 9 4q3 -6 9 -6M205 46q5 -1 8 4q1 -5 7 -5"/></g>
    <path fill="#6aaaae" d="M0 70L71 49 170 81 199 76 267 108H0Z"/>
    <path fill="#397d89" d="M0 40L53 55 63 52 117 66 162 97 210 112H0Z"/>
    <path fill="url(#sea)" d="M0 99H440V186H0Z"/>
    <path fill="#103f54" d="M0 56L58 76 70 84 110 93 143 110 134 114 98 113 104 120 0 124Z"/>
    <path fill="#0b354b" d="M440 70L400 89 390 106 371 111 342 117 440 125ZM119 147L146 134 163 116 179 111 186 104 208 108 214 125 222 132 246 141 247 147Z"/>
    <g fill="none" stroke-linecap="round" stroke="#ffe1ad" stroke-width="2"><path d="M247 103H339M263 109H327M283 115H340M268 121H314M294 129H321M254 136H299M290 144H314M265 155H295"/></g>
    <path fill="#0c4258" d="M0 137Q42 128 80 149T221 169T440 146V187H0Z"/>
    <path fill="#092f45" d="M0 158Q62 179 168 171T336 176T440 155V187H0Z"/>
    </svg></section>
    <article><div class="row"><div><div class="label">TIDE HEIGHT</div><strong id="height">—</strong> <b>m</b></div>
    <div class="when"><div class="label">LOCAL TIME</div><h2 id="when">12 PM</h2></div></div>
    <canvas id="plot" aria-label="Daily tide curve"></canvas>
    <div class="times"><span>12 AM</span><span>6 AM</span><span>12 PM</span><span>6 PM</span><span>12 AM</span></div>
    <div class="controls"><button id="earlier" aria-label="Earlier">−</button><button id="save">Save time</button><button id="later" aria-label="Later">+</button></div>
    <footer><span class="dot"></span><span id="sheet" role="status">Connecting worksheet…</span></footer>
    </article></main></body></html>
    """#

    static let styles = #"""
    *{box-sizing:border-box}body{margin:0;color:#0c3645;background:#f3f7f6;font:16px -apple-system,sans-serif}
    main{margin:auto;max-width:1000px}header,.row,.controls,.times,footer{display:flex;align-items:center;justify-content:space-between}
    .coast{background:linear-gradient(#a1d8e3 10%,#ffe1be 76%);padding:24px 24px 0}
    header,.label{font-weight:700;font-size:11px;letter-spacing:1.7px}h1{font:normal clamp(32px,10vw,56px)/1.1 Georgia,serif;letter-spacing:-1.6px;margin:20px 0 7px}
    p{font-size:13px;margin:0;color:#244f5c}svg{display:block;width:calc(100% + 48px);margin:0 -24px}
    article{padding:24px;max-width:600px;margin:auto;width:100%}.label,.times{color:#486976}strong,h2{font-variant-numeric:tabular-nums}
    .label{margin-bottom:4px}strong{font-size:38px;letter-spacing:-1px}b{font-size:22px}.when{text-align:right}h2{font-size:24px;margin:8px 0 0}
    canvas{display:block;width:100%;height:clamp(96px,17vh,164px);touch-action:pan-y}.times{font-size:11px;font-weight:600}
    button{font:600 16px -apple-system,sans-serif;border:none;border-radius:24px;color:white;background:#086275;height:48px;flex:1;touch-action:manipulation}
    .controls{margin:24px 0 18px;gap:14px}button:first-child,button:last-child{flex:0 0 48px;font-size:25px;background:#dcebea;color:#134e5a}
    button:active{opacity:.7}footer{font-size:13px;justify-content:center;gap:7px;color:#34616d}.dot{background:#00846c;border-radius:50%;width:8px;height:8px}
    @media(min-width:720px){main{display:grid;grid-template-columns:1fr 1fr;align-items:center;min-height:100vh}.coast{border-radius:16px;overflow:hidden;margin:12px}.controls{margin-top:16px}}
    @media(orientation:landscape) and (max-height:520px){
      main{display:grid;grid-template-columns:1fr 1fr;align-items:center;min-height:100vh}
      .coast{border-radius:16px;overflow:hidden;margin:8px;padding:18px 18px 0}
      header{font-size:10px;letter-spacing:1px}h1{font-size:clamp(28px,4.5vw,40px);margin-top:14px}
      svg{width:calc(100% + 36px);margin:0 -18px}article{padding:14px}.controls{margin:14px 0}
    }
    """#

    static let script = #"""
    (async () => {
      const el = id => document.getElementById(id);
      const {station,height} = await (await fetch('./data.json')).json();
      el('station').textContent = station;
      const canvas = el('plot'), c = canvas.getContext('2d');
      let hour = 12;
      const time = h => (h%12 || 12) + (h<12 || h===24 ? ' AM' : ' PM');
      function draw() {
        const w=canvas.clientWidth, h=canvas.clientHeight, d=devicePixelRatio;
        canvas.width=w*d; canvas.height=h*d; c.scale(d,d);
        const x=i=>8+(w-16)*i/24, y=i=>h-10-height[i]*(h-26)/3.1;
        c.lineWidth=1; c.strokeStyle='#c8dddf'; c.setLineDash([3,4]);
        for(let i=0;i<=24;i+=6){c.beginPath();c.moveTo(x(i),10);c.lineTo(x(i),h-4);c.stroke()}
        c.setLineDash([]); c.beginPath(); c.moveTo(x(0),y(0));
        for(let i=1;i<=24;i++) {
          const step=(x(i)-x(i-1))/3;
          const previous=(y(i)-y(Math.max(0,i-2)))/6, next=(y(Math.min(24,i+1))-y(i-1))/6;
          c.bezierCurveTo(x(i-1)+step,y(i-1)+previous,x(i)-step,y(i)-next,x(i),y(i));
        }
        c.lineWidth=3;c.strokeStyle='#08798b';c.stroke();c.lineTo(x(24),h);c.lineTo(x(0),h);
        const fill=c.createLinearGradient(0,0,0,h);fill.addColorStop(0,'#67c8c7');fill.addColorStop(1,'#e7f1ef');c.fillStyle=fill;c.fill();
        c.beginPath();c.moveTo(x(hour),8);c.lineTo(x(hour),h-2);c.strokeStyle='#183e50';c.lineWidth=1;c.stroke();
        c.beginPath();c.arc(x(hour),y(hour),6,0,2*Math.PI);c.fillStyle='#f88e50';c.fill();c.lineWidth=2;c.stroke();
        el('height').textContent=height[hour].toFixed(1);el('when').textContent=time(hour);
        document.body.dataset.rendered='tides';
      }
      new ResizeObserver(draw).observe(canvas);draw();
      el('earlier').onclick=()=>{hour=(hour+23)%24;draw()};
      el('later').onclick=()=>{hour=(hour+1)%24;draw()};
      canvas.onclick=e=>{hour=Math.min(24,Math.max(0,Math.round((e.offsetX-8)*24/(canvas.clientWidth-16))));draw()};
      const api=window.clubhouse.data;
      async function refresh(){
        const row=await api.get('saved-hour');
        el('sheet').textContent=row.exists ? 'Worksheet · '+time(row.value)+' saved · Rev '+row.revision : 'Worksheet connected · Ready to save';
      }
      api.subscribe(refresh);
      el('save').onclick=async()=>{await api.set('saved-hour',hour);await refresh()};
      await refresh();
    })();
    """#
}
#endif

#if canImport(CryptoKit)
extension CompanionAgentArtifactFixture {
    static let orbit = #"""
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>
    *{box-sizing:border-box}body{margin:0;background:#121426;color:#f9f4ef;font:16px -apple-system,sans-serif}
    main{padding:26px 24px;margin:auto;max-width:560px}header,section,footer,.row{display:flex;align-items:center;justify-content:space-between}
    header,footer{font-size:12px;letter-spacing:1.5px;font-weight:600;color:#bfb8f5}header svg{width:38px}
    h1{font-size:clamp(30px,10vw,54px);font-weight:600;letter-spacing:-1.3px;margin:16px 0 4px}p{color:#c2c4de;margin:0;font-size:15px}
    canvas{display:block;width:100%;aspect-ratio:1.14}article{padding:17px 19px;border:1px solid #424461;background:#20223a;border-radius:22px}
    strong{font-size:22px;font-variant-numeric:tabular-nums}input{width:100%;margin:14px 0;accent-color:#cfbbff;height:34px}
    button{font:600 16px -apple-system,sans-serif;color:#f2efff;background:#363855;border:none;border-radius:24px;padding:14px 20px;flex:1}
    section{gap:10px}button:last-child{background:#d5c3ff;color:#20173b;flex:1.2}footer{letter-spacing:0;justify-content:center;gap:7px;margin:18px 0;font-size:13px}
    @media(min-width:700px){main{max-width:930px;display:grid;align-items:center;grid-template-columns:1fr 1fr;gap:0 24px}canvas{grid-column:1;grid-row:1/5}h1{margin-top:4px}article{margin-top:15px}}
    @media(prefers-reduced-motion:reduce){*{scroll-behavior:auto}}
    </style></head><body><main>
    <div><header><span>ORBITAL LAB &nbsp; / &nbsp; 01</span><svg viewBox="0 0 48 36" xmlns="http://www.w3.org/2000/svg" aria-label="Orbital diagram">
    <circle cx="24" cy="18" r="10" fill="#ffb490"/><ellipse cx="24" cy="18" rx="23" ry="7" transform="rotate(-26 24 18)" stroke="#efe7ff" stroke-width="2" fill="none"/></svg></header>
    <h1>Ring dynamics</h1><p>Explore a miniature planetary system.</p></div>
    <canvas id="sky" aria-label="Animated planetary system"></canvas>
    <article><div class="row"><label for="tilt">Orbital tilt</label><strong id="degrees">24°</strong></div>
    <input id="tilt" type="range" min="0" max="60" value="24">
    <section><button id="play">Pause</button><button id="save">Save tilt</button></section></article>
    <footer id="sheet" role="status">Connecting worksheet…</footer></main>
    <script>
    (() => {
      const $=id=>document.getElementById(id), canvas=$('sky'), c=canvas.getContext('2d');
      const stars=Array.from({length:125},(_,n)=>[Math.sin(n*498.7)*.49, Math.cos(n*49)*.42, .4+n%4*.25]);
      let angle=0, last=0, active=!matchMedia('(prefers-reduced-motion: reduce)').matches;
      function draw() {
        const w=canvas.width,h=canvas.height;
        c.setTransform(w/360,0,0,w/360,w/2,h/2);c.clearRect(-180,-180,360,360);
        for(const [x,y,r] of stars){c.fillStyle='rgba(225,220,255,.62)'; c.beginPath();c.arc(x*360,y*360,r,0,Math.PI*2);c.fill()}
        c.rotate(-$('tilt').value*Math.PI/180);
        function ball(x,y,r,a,b){
          const g=c.createRadialGradient(x-r*.37,y-r*.55,1,x,y,r);
          g.addColorStop(0,a);g.addColorStop(1,b);c.fillStyle=g;c.beginPath();c.arc(x,y,r,0,Math.PI*2);c.fill()
        }
        function rings(back) {
          for(let i=0;i<9;i++){
            c.beginPath();c.ellipse(0,0,99+i*8,32+i*3,0,back?Math.PI:0,back?2*Math.PI:Math.PI);
            c.strokeStyle=i===7?'#f2b99f':i%2?'#8276ba':'#49496e';c.lineWidth=i===5?5:1.3;c.stroke()
          }
          for(let n=0;n<3;n++){const t=angle*(1+n*.3)+n*2.4+.7;
            if((Math.sin(t)<0)===back)ball(Math.cos(t)*(155-n*24),Math.sin(t)*(53-n*9),9-n*2,'#fff7de','#a896e9')
          }
        }
        rings(true);ball(0,0,75,'#ffe8a9','#d75c7f');rings(false);
        document.body.dataset.rendered='orbit';
      }
      function frame(now) {
        if(last) angle+=Math.min(80,now-last)/2400;
        last=now;draw();animation=requestAnimationFrame(frame);
      }
      function resize() {
        canvas.width=canvas.clientWidth*devicePixelRatio;
        canvas.height=canvas.clientHeight*devicePixelRatio;
        draw();
      }
      resize();new ResizeObserver(resize).observe(canvas);
      let animation=active?requestAnimationFrame(frame):0;
      $('tilt').oninput=()=>{$('degrees').textContent=$('tilt').value+'°';draw()};
      $('play').textContent=active?'Pause':'Play';
      $('play').onclick=()=>{
        active=!active;$('play').textContent=active?'Pause':'Play';
        if(active){last=0;animation=requestAnimationFrame(frame)}else cancelAnimationFrame(animation);
      };
      const api=window.clubhouse.data;
      async function refresh(){const row=await api.get('tilt');$('sheet').textContent=row.exists?'Worksheet · '+row.value+'° saved · Rev '+row.revision:'Worksheet connected · Ready to save'}
      api.subscribe(refresh);refresh();
      $('save').onclick=async()=>{await api.set('tilt',Number($('tilt').value));await refresh()};
    })();
    </script></body></html>
    """#
}
#endif
