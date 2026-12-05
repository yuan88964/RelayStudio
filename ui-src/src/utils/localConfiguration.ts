export function describeWorkspace(workspace: string, exists: boolean): string {
  if (!workspace) return '尚未选择项目目录，请选择后保存。';
  if (!exists) return '已保存的目录不存在，请重新选择。不会自动改用其他目录。';
  return '项目目录已保存；不会移动或删除原有项目。';
}
