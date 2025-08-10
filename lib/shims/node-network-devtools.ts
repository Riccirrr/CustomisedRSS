export function register() {}
export function useRegisterRequest() {
  // 返回一个透传的中间件/包装器，什么也不做
  return (handler: any) => handler;
}
