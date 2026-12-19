// Local route availability without signing in, saving settings or starting a turn.
// 6 checks. Hosted billing/provider behavior remains an environment gate.
async page=>{
  const origin=await page.evaluate(()=>location.origin),results=[]
  for(const route of ['/usage','/settings/antigravity','/fit','/comparisons','/users/log-in','/users/register']){
    const response=await page.goto(origin+route)
    await page.waitForFunction(()=>!!window.liveSocket?.main?.isConnected())
    await page.waitForLoadState('networkidle')
    const state=await page.evaluate(()=>({title:document.title,connected:!!window.liveSocket?.main?.isConnected(),heading:document.querySelector('h1,h2')?.textContent.trim()}))
    results.push({name:'Local route remains available '+route,ok:response.status()===200&&state.connected,status:response.status(),url:page.url(),...state})
  }
  return results
}
