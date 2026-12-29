import { bootstrap } from './metrics'
self.onmessage = ({ data }) => {
  const { units, iterations, seed, stratified } = data
  self.postMessage(bootstrap(units,iterations,seed,stratified))
}
