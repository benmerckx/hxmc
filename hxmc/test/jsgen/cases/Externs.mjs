// an ES module of Externs.hx's: a default export, named ones, one of them an object of others
export default function Point(x) { this.x = x; }
export class Named { hi() { return "named"; } }
export const Ns = { Inner: class { hi() { return "inner"; } } };
export const A = 1, B = 2;
