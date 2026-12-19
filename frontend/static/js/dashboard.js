/* Offline charts. No dependencies, network requests, or generated sample values. */
const dashboardTooltip = document.createElement('div');
dashboardTooltip.className = 'dash-chart-tooltip';
dashboardTooltip.hidden = true;
dashboardTooltip.setAttribute('aria-hidden', 'true');
document.body.append(dashboardTooltip);

function chartDetail(element, text, keyboard = true) {
  element.dataset.chartDetail = text;
  if (keyboard) {
    element.setAttribute('tabindex', '0');
    element.setAttribute('role', 'img');
    element.setAttribute('aria-label', text.replaceAll('\n', '. '));
  }
  return element;
}

function showChartDetail(event) {
  const mark = event.target.closest('[data-chart-detail]');
  dashboardTooltip.hidden = !mark;
  if (!mark) return;
  dashboardTooltip.textContent = mark.dataset.chartDetail;
  const bounds = mark.getBoundingClientRect();
  const x = event.type === 'focusin' ? bounds.left : event.clientX;
  const y = event.type === 'focusin' ? bounds.bottom : event.clientY;
  const gap = 8;
  const width = dashboardTooltip.offsetWidth;
  const height = dashboardTooltip.offsetHeight;
  dashboardTooltip.style.left = `${Math.max(gap, Math.min(x + gap, innerWidth - width - gap))}px`;
  const top = y + gap + height <= innerHeight ? y + gap : y - height - gap;
  dashboardTooltip.style.top = `${Math.max(gap, top)}px`;
}

function hideChartDetail() {
  dashboardTooltip.hidden = true;
}

const dashboardLayout = document.querySelector('.dash-layout');
dashboardLayout?.addEventListener('pointermove', showChartDetail);
dashboardLayout?.addEventListener('pointerleave', hideChartDetail);
dashboardLayout?.addEventListener('focusin', showChartDetail);
dashboardLayout?.addEventListener('focusout', hideChartDetail);
window.addEventListener('wheel', hideChartDetail, { passive: true });
document.addEventListener('keydown', event => {
  if (event.key === 'Escape') hideChartDetail();
});

function renderDashboard() {
  'use strict';
  const source = document.getElementById('dashboard-data');
  if (!source) return;
  hideChartDetail();
  const d = JSON.parse(source.textContent), ns = 'http://www.w3.org/2000/svg';
  const colors = ['#154734','#1f5a43','#334155','#475569','#64748b','#71717a','#b45309','#94a3b8'];
  const sparkColors = ['#1d4ed8','#b45309','#15803d','#b91c1c'];
  const statusColors = {'Approved':'#154734','For Review':'#b45309','Reviewed':'#ea580c','Draft':'#64748b','Rejected':'#b91c1c'};
  const categoryColors = ['#154734','#334155','#64748b','#b45309'];
  const outcomeColors = {'Acceptable':'#154734','Needs Review':'#b45309','Needs Recanvass':'#64748b','Reject':'#b91c1c'};
  const months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  const el = (name, attrs = {}, text) => {
    const node = document.createElementNS(ns, name);
    Object.entries(attrs).forEach(([k,v]) => node.setAttribute(k,v));
    if (text !== undefined) node.textContent = text;
    return node;
  };
  function svg(container, width, height, description) {
    const root = el('svg', {viewBox:`0 0 ${width} ${height}`, role:'group', 'aria-label':description});
    document.getElementById(container).replaceChildren(root);
    return root;
  }
  function axes(root, max, width, height, bottom = 24) {
    const top = 16, left = 27, right = width - 5, floor = height - bottom;
    const target = Math.max(1,max/4);
    const unit = 10**Math.floor(Math.log10(target));
    const step = unit*[1,2,2.5,5,10].find(value=>value*unit>=target);
    const ticks = Math.max(1,Math.ceil(max/step));
    const cap = step*ticks;
    for (let i=0; i<=ticks; i++) {
      const y = floor - (floor-top)*i/ticks;
      root.append(el('line', {x1:left,y1:y,x2:right,y2:y,stroke:'#f0f0f2','stroke-width':1}));
      root.append(el('text', {x:left-7,y:y+4,'text-anchor':'end',fill:'#71717a','font-size':11},i*step));
    }
    return {left,right,floor,top,cap};
  }
  function bars(id, rows, minWidth, palette) {
    hideChartDetail();
    const container = document.getElementById(id);
    const width = Math.max(minWidth,container.clientWidth);
    const height = container.clientHeight;
    const root = svg(id,width,height,rows.map(r=>`${r.label}: ${r.count}${r.kind ? ' '+r.kind : ''}`).join('; '));
    const a = axes(root,Math.max(0,...rows.map(r=>r.count)),width,height,25);
    const slot = (a.right-a.left)/rows.length;
    rows.forEach((r,i) => {
      const center = a.left+slot*(i+.5);
      const h = (a.floor-a.top)*r.count/a.cap, width = slot*.45;
      const rect = el('rect', {x:center-width/2,y:a.floor-h,width,height:h,rx:6,fill:palette[i%palette.length]});
      const mark = chartDetail(el('g'), `${r.label}: ${r.count}${r.kind ? ' '+r.kind : ''}`);
      mark.append(rect);
      mark.append(el('text',{x:center,y:a.floor+17,'text-anchor':'middle',fill:'#71717a','font-size':12},r.label));
      root.append(mark);
    });
  }
  function monthDetails(root, points, axes, height, slot, describe) {
    points.forEach(([x], index) => {
      const target = el('rect', {
        x: x - slot / 2, y: axes.top, width: slot, height: height - axes.top,
        fill: 'transparent'
      });
      root.append(chartDetail(target, describe(index)));
    });
  }
  function drawTrend(root, points, floor) {
    if (!points.length) return;
    const first = points[0], last = points[points.length - 1];
    const curve = points.slice(1).reduce((path,[x,y],index) => {
      const [previousX,previousY] = points[index];
      const midpoint = (previousX+x)/2;
      return path + ` C ${midpoint} ${previousY} ${midpoint} ${y} ${x} ${y}`;
    },`M ${first[0]} ${first[1]}`);
    root.append(el('path',{d:`${curve} L ${last[0]} ${floor} H ${first[0]} Z`,fill:'#154734',opacity:0.07}));
    root.append(el('path',{d:curve,fill:'none',stroke:'#154734','stroke-width':2}));
    points.forEach(([cx,cy])=>root.append(el('circle',{cx,cy,r:3.1,fill:'#fff',stroke:'#154734','stroke-width':1.5})));
  }
  const currentMonths = months.slice(0,d.monthly_totals.length);
  const kpiSeries = [
    currentMonths.map((label,i)=>({label,count:d.monthly.PPMP[i]})).slice(-6),
    d.pending,
    d.pipeline.filter(row=>row.label!=='Inventory').map(row=>({
      label:row.label,count:d.statuses[row.label].find(status=>status.label==='Approved')?.count || 0
    })),
    d.inventory.low_by_category
  ];
  const kpiSeriesLabels = ['PPMP records added by month','Pending reviews by module','Approved documents by module','Low-stock items by category'];
  document.querySelectorAll('[data-kpi-chart]').forEach(node=>{
    const index = Number(node.dataset.kpiChart);
    const series = kpiSeries[index];
    const summary = series.map(({label,count})=>`${label}: ${count}`).join('; ');
    const title = `${kpiSeriesLabels[index]}${summary ? '. '+summary : ': none'}`;
    node.removeAttribute('title');
    node.replaceChildren();
    const peak = Math.max(0,...series.map(row=>row.count));
    if (!peak) return;
    const graph = el('svg',{viewBox:'0 0 72 30',role:'img','aria-label':title});
    const points = series.map(({count},i)=>[
      series.length === 1 ? 36 : 2 + i*68/(series.length - 1),
      28 - 25*count/peak
    ]);
    const line = chartDetail(el('polyline', {
      points: points.map(point=>point.join(',')).join(' '), fill:'none',
      stroke:sparkColors[index], 'stroke-width':1.75, 'stroke-linecap':'round', 'stroke-linejoin':'round'
    }), title, false);
    graph.append(line);
    if (points.length === 1) graph.append(el('circle',{cx:36,cy:points[0][1],r:2,fill:sparkColors[index]}));
    node.append(graph);
  });
  function donut(id, rows) {
    hideChartDetail();
    const total = rows.reduce((s,r)=>s+r.count,0), chart = document.getElementById(id+'-chart');
    const ring = el('svg', { viewBox: '0 0 100 100', 'aria-hidden': 'true' });
    let offset = 0;
    const nonzero = rows.filter(row => row.count > 0);
    nonzero.forEach(row => {
      const length = row.count / total * 100;
      const gap = nonzero.length > 1 ? Math.min(length*.3,.65) : 0;
      const segment = el('circle', {
        cx: 50, cy: 50, r: 42, fill: 'none', stroke: row.color, 'stroke-width': 16,
        pathLength: 100, 'stroke-dasharray': `${length-gap} ${100-length+gap}`,
        'stroke-dashoffset': -offset-gap/2, transform: 'rotate(-90 50 50)'
      });
      ring.append(chartDetail(segment, `${row.label}: ${row.count} (${row.percent}%)`, false));
      offset += length;
    });
    chart.querySelector('svg')?.remove();
    chart.prepend(ring);
    chart.setAttribute('aria-label',`${total} total. ${rows.map(r=>`${r.label}: ${r.count} (${r.percent}%)`).join('; ')}`);
    document.getElementById(id+'-total').textContent = total.toLocaleString('en-US');
    const legend = document.getElementById(id+'-legend'); legend.replaceChildren();
    rows.forEach(r=>{
      const li = document.createElement('li'), dot = document.createElement('span'), label = document.createElement('span'), value = document.createElement('span');
      dot.className='dash-dot'; dot.style.background=r.color;
      label.className='legend-label'; label.textContent=r.label;
      value.className='legend-value'; value.textContent=r.count.toLocaleString('en-US');
      li.append(dot,label,value); legend.append(li);
      li.tabIndex = 0;
      li.setAttribute('aria-label', `${r.label}: ${r.count} (${r.percent}%)`);
      chartDetail(li, li.getAttribute('aria-label'), false);
    });
    if (!total) {const empty=document.createElement('li');empty.textContent='No records';legend.append(empty);}
  }
  const pipelinePeriod = document.getElementById('pipeline-period');
  const drawPipeline = () => {
    const rows = pipelinePeriod.value === 'year'
      ? d.pipeline.map(row => ({...row, count:row.year_count})) : d.pipeline;
    bars('pipeline-chart',rows,450,colors);
  };
  pipelinePeriod.onchange = drawPipeline;
  drawPipeline();
  bars('nlp-chart',d.nlp,335,d.nlp.map(r=>outcomeColors[r.label] || r.color));
  const statusModule = document.getElementById('status-module');
  statusModule.onchange = () => donut('status',(d.statuses[statusModule.value] || d.statuses.all)
    .map(row=>({...row,color:statusColors[row.label] || row.color})));
  statusModule.onchange();
  donut('category',d.inventory.categories.map((row,i)=>({...row,color:categoryColors[i%categoryColors.length]})));
  donut('pending',d.pending);
  document.getElementById('monthly-total').textContent = d.monthly_summary.total.toLocaleString('en-US');
  document.getElementById('monthly-peak').textContent = d.monthly_summary.peak_month
    ? `${d.monthly_summary.peak_month} · ${d.monthly_summary.peak}` : '—';

  const added = d.inventory.added;
  const trendContainer = document.getElementById('inventory-trend');
  const trendWidth = Math.max(245, trendContainer.clientWidth);
  const trendHeight = trendContainer.clientHeight;
  const trend = svg('inventory-trend',trendWidth,trendHeight,
    `Inventory records added in ${d.year}: ${added.map((value,i)=>`${months[i]} ${value}`).join('; ')}`);
  const trendAxes = axes(trend,Math.max(...added),trendWidth,trendHeight,22);
  const trendPoints = added.map((count,i) => [
    trendAxes.left + (trendAxes.right-trendAxes.left)*(i+.5)/added.length,
    trendAxes.floor - (trendAxes.floor-trendAxes.top)*count/trendAxes.cap
  ]);
  drawTrend(trend,trendPoints,trendAxes.floor);
  trendPoints.forEach(([x],i)=>{
    trend.append(el('text',{x,y:trendAxes.floor+15,'text-anchor':'middle','font-size':11,fill:'#71717a'},months[i]));
  });
  const trendSlot = (trendAxes.right - trendAxes.left) / added.length;
  monthDetails(trend, trendPoints, trendAxes, trendHeight, trendSlot,
    index => `${months[index]} ${d.year} · Inventory records added: ${added[index]}`);
  // Flask JSON sorts object keys; preserve the approved series/legend order.
  const monthlyEntries=['PPMP','APP','PR','PO','Others'].map(key=>[key,d.monthly[key]]);
  const totals=d.monthly_totals;
  const monthContainer = document.getElementById('monthly-chart');
  const monthWidth = Math.max(285, monthContainer.clientWidth);
  const monthHeight = monthContainer.clientHeight;
  const chart=svg('monthly-chart',monthWidth,monthHeight,`${d.year} documents created per month. `+totals.map((value,i)=>`${months[i]}: ${value}`).join('; '));
  const a=axes(chart,Math.max(...totals),monthWidth,monthHeight,22), slot=(a.right-a.left)/12;
  const totalPoints=totals.map((value,i)=>[a.left+slot*(i+.5),a.floor-(a.floor-a.top)*value/a.cap]);
  drawTrend(chart,totalPoints,a.floor);
  const breakdown = document.getElementById('monthly-breakdown');
  const legend = document.getElementById('monthly-legend');
  if (breakdown && legend) {
    const moduleColors = ['#1d4ed8','#15803d','#b45309','#b91c1c','#64748b'];
    const lines = [];
    if (breakdown.open) {
      legend.replaceChildren();
      monthlyEntries.forEach(([label, values], index) => {
        const color = moduleColors[index];
        const toDate = values.slice(0,totals.length);
        const annualTotal = toDate.reduce((sum,count)=>sum+count,0);
        const item = document.createElement('li');
        const dot = document.createElement('span');
        dot.className = 'dash-dot';
        dot.style.background = color;
        dot.setAttribute('aria-hidden','true');
        item.append(dot,document.createTextNode(`${label}: ${annualTotal.toLocaleString('en-US')}`));
        legend.append(item);
        const points = toDate.map((count,i)=>[totalPoints[i][0], a.floor-(a.floor-a.top)*count/a.cap]);
        lines.push(el('polyline',{points:points.map(point=>point.join(',')).join(' '),fill:'none',stroke:color,'stroke-width':2,'aria-hidden':'true'}));
      });
      chart.append(...lines);
    }
    breakdown.ontoggle = renderDashboard;
  }
  months.forEach((month,i)=>chart.append(el('text',{x:a.left+slot*(i+.5),y:a.floor+16,'text-anchor':'middle','font-size':11,fill:'#71717a'},month)));
  monthDetails(chart, totalPoints, a, monthHeight, slot, index => [
    `${months[index]} ${d.year} · Total: ${totals[index]}`,
    ...monthlyEntries.map(([label, values]) => `${label}: ${values[index]}`)
  ].join('\n'));
  const all=document.getElementById('show-all-reviews');
  function showReviews(e) {e?.preventDefault(); const more=document.getElementById('more-reviews');if(more){more.hidden=!more.hidden;all?.setAttribute('aria-expanded',String(!more.hidden));}}
  if(all)all.onclick=showReviews;
  document.querySelectorAll('.dash-table-scroll').forEach(wrap=>{
    wrap.tabIndex=0;wrap.setAttribute('role','region');
    wrap.setAttribute('aria-label',wrap.closest('.dash-panel').querySelector('h3').textContent.trim()+' table; scroll for more columns');
  });
}
renderDashboard();
document.addEventListener('psms:dashboard-data',renderDashboard);
let dashboardResize;
window.addEventListener('resize',()=>{
  cancelAnimationFrame(dashboardResize);
  dashboardResize=requestAnimationFrame(renderDashboard);
});
