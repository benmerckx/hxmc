export default class Point {
	constructor(x) {
		this.x = x;
	}
}

export class Named {
	hi() {
		return "named";
	}
}

export const A = 1;

export function twice(x) {
	return x * 2;
}
