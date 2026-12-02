/* Offline charts. No dependencies, network requests, or generated sample values. */
function renderDashboard() {
  'use strict';
  const source = document.getElementById('dashboard-data');
  if (!source) return;
  const d = JSON.parse(source.textContent), ns = 'http://www.w3.org/2000/svg';
  const colors = ['#2678ee','#119361','#e2a400','#ed8032','#e84658','#8a56d9','#1999a6','#667586'];
  const months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  const el = (name, attrs = {}, text) => {
    const node = document.createElementNS(ns, name);
    Object.entries(attrs).forEach(([k,v]) => node.setAttribute(k,v));
    if (text !== undefined) node.textContent = text;
    return node;
  };
  function svg(container, width, height, description) {
    const root = el('svg', {viewBox:`0 0 ${width} ${height}`, role:'img', 'aria-label':description});
    root.append(el('title', {}, description));
    document.getElementById(container).replaceChildren(root);
    return root;
  }
  function axes(root, max, width, height, bottom = 24) {
    const top = 16, left = 27, right = width - 5, floor = height - bottom;
    const step = Math.max(1, Math.ceil(max / 4)), cap = step * 4;
    for (let i=0; i<=4; i++) {
      const y = floor - (floor-top)*i/4;
      root.append(el('line', {x1:left,y1:y,x2:right,y2:y,stroke:'#edf1f6','stroke-width':1}));
      root.append(el('text', {x:left-7,y:y+4,'text-anchor':'end',fill:'#243149','font-size':11,'font-weight':650},i*step));
    }
    return {left,right,floor,top,cap};
  }
  function bars(id, rows, minWidth, palette) {
    const container = document.getElementById(id);
    const width = Math.max(minWidth,container.clientWidth);
    const height = container.clientHeight;
    const root = svg(id,width,height,rows.map(r=>`${r.label}: ${r.count}${r.kind ? ' '+r.kind : ''}`).join('; '));
    const a = axes(root,Math.max(0,...rows.map(r=>r.count)),width,height,25);
    const slot = (a.right-a.left)/rows.length;
    rows.forEach((r,i) => {
      const h = (a.floor-a.top)*r.count/a.cap, x = a.left+slot*i+slot*.11;
      const rect = el('rect', {x,y:a.floor-h,width:slot*.78,height:h,rx:4,fill:palette[i%palette.length]});
      rect.append(el('title', {},`${r.label}: ${r.count}${r.kind ? ' '+r.kind : ''}`)); root.append(rect);
      root.append(el('text',{x:x+slot*.39,y:a.floor-h-4,'text-anchor':'middle',fill:'#10182a','font-size':14,'font-weight':750},r.count));
      root.append(el('text',{x:x+slot*.39,y:a.floor+17,'text-anchor':'middle',fill:'#18233a','font-size':11,'font-weight':650},r.label));
    });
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
    node.title = title;
    node.replaceChildren();
    const peak = Math.max(0,...series.map(row=>row.count));
    if (!peak) return;
    const graph = el('svg',{viewBox:'0 0 70 35',role:'img','aria-label':title});
    const barWidth = 70/series.length;
    series.forEach(({count},i)=>{
      const height = 34*count/peak;
      graph.append(el('rect',{x:i*barWidth,y:35-height,width:Math.max(1,barWidth-2),height,rx:1,fill:'#76d89d'}));
    });
    node.append(graph);
  });
  function donut(id, rows, percentagesOnly = false) {
    const total = rows.reduce((s,r)=>s+r.count,0), chart = document.getElementById(id+'-chart');
    let angle = 0;
    const stops = rows.filter(r=>r.count).map(r => {
      const start = angle; angle += r.count/total*360;
      return `${r.color} ${start}deg ${angle}deg`;
    });
    chart.style.background = total ? `conic-gradient(${stops.join(',')})` : '#edf1f5';
    chart.setAttribute('aria-label',`${total} total. ${rows.map(r=>`${r.label}: ${r.count} (${r.percent}%)`).join('; ')}`);
    document.getElementById(id+'-total').textContent = total.toLocaleString('en-US');
    const legend = document.getElementById(id+'-legend'); legend.replaceChildren();
    rows.forEach(r=>{
      const li = document.createElement('li'), dot = document.createElement('span'), label = document.createElement('span'), value = document.createElement('span');
      dot.className='dash-dot'; dot.style.background=r.color;
      label.className='legend-label'; label.textContent=r.label;
      value.className='legend-value'; value.textContent=percentagesOnly ? `${r.percent}%` : `${r.count} (${r.percent}%)`;
      li.title=`${r.label}: ${r.count} records (${r.percent}%)`;
      li.append(dot,label,value); legend.append(li);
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
  bars('nlp-chart',d.nlp,335,d.nlp.map(r=>r.color));
  const statusModule = document.getElementById('status-module');
  statusModule.onchange = () => donut('status',d.statuses[statusModule.value] || d.statuses.all);
  statusModule.onchange();
  donut('category',d.inventory.categories,true);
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
  trend.append(el('polyline',{points:trendPoints.map(p=>p.join(',')).join(' '),fill:'none',stroke:'#118455','stroke-width':2}));
  trendPoints.forEach(([x,y],i)=>{
    const dot=el('circle',{cx:x,cy:y,r:3,fill:'#118455'});
    dot.append(el('title',{},`${months[i]}: ${added[i]}`));
    trend.append(dot,el('text',{x,y:trendAxes.floor+15,'text-anchor':'middle','font-size':9,fill:'#172061'},months[i]));
  });
  const monthlyColors=['#428fff','#22a568','#ffbf32','#ff4865','#96aaba'];
  // Flask JSON sorts object keys; preserve the approved series/legend order.
  const monthlyEntries=['PPMP','APP','PR','PO','Others'].map(key=>[key,d.monthly[key]]);
  const totals=d.monthly_totals;
  const monthContainer = document.getElementById('monthly-chart');
  const monthWidth = Math.max(285, monthContainer.clientWidth);
  const monthHeight = monthContainer.clientHeight;
  const chart=svg('monthly-chart',monthWidth,monthHeight,`${d.year} documents created per month. `+totals.map((value,i)=>`${months[i]}: ${value}`).join('; '));
  const a=axes(chart,Math.max(...totals),monthWidth,monthHeight,22), slot=(a.right-a.left)/12;
  const legend = document.getElementById('monthly-legend');
  legend.replaceChildren();
  monthlyEntries.forEach(([label,values],series)=>{
    const color=monthlyColors[series];
    const item=document.createElement('span'), dot=document.createElement('i');dot.className='dash-dot';dot.style.background=color;item.append(dot,document.createTextNode(label));legend.append(item);
    const points=values.slice(0,totals.length).map((value,i)=>[a.left+slot*(i+.5),a.floor-(a.floor-a.top)*value/a.cap]);
    chart.append(el('polyline',{points:points.map(p=>p.join(',')).join(' '),fill:'none',stroke:color,'stroke-width':2}));
    points.forEach(([x,y],i)=>{
      if (!values[i]) return;
      const marker=el('circle',{cx:x,cy:y,r:3,fill:color});
      marker.append(el('title',{},`${months[i]} · ${label}: ${values[i]}`));
      chart.append(marker);
    });
  });
  const totalPoints=totals.map((value,i)=>[a.left+slot*(i+.5),a.floor-(a.floor-a.top)*value/a.cap]);
  chart.append(el('polyline',{points:totalPoints.map(p=>p.join(',')).join(' '),fill:'none',stroke:'#12834c','stroke-width':2.5,'stroke-dasharray':'4 2'}));
  totalPoints.forEach(([x,y],i)=>{
    const marker=el('circle',{cx:x,cy:y,r:2.8,fill:'#fff',stroke:'#12834c','stroke-width':1.5});
    marker.append(el('title',{},`${months[i]} total: ${totals[i]}`));
    chart.append(marker);
  });
  if (d.monthly_summary.peak) {
    const [x,y]=totalPoints[totals.indexOf(d.monthly_summary.peak)];
    chart.append(el('text',{x,y:Math.max(11,y-6),'text-anchor':'middle',fill:'#125a35','font-size':12,'font-weight':750},d.monthly_summary.peak));
  }
  months.forEach((month,i)=>chart.append(el('text',{x:a.left+slot*(i+.5),y:a.floor+16,'text-anchor':'middle','font-size':9,fill:'#172061'},month)));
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
