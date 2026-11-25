/**
 * 与 Android / iOS 端对齐的数据模型。
 */

export interface Account {
  uid: string;
  name: string;
  school: string;
  cookie: string;
}

export interface Lesson {
  id: string;
  title: string;
}

export interface ProblemOption {
  label: string;
  text: string;
}

export interface Problem {
  id: string;
  type: number;
  body: string;
  options: ProblemOption[];
  dt: number;
  cover: string;
  limit: number;
}

export interface Slide {
  id: string;
  index: number;
  cover: string;
  problem: Problem | null;
}

export interface Presentation {
  id: string;
  title: string;
  slides: Slide[];
}

export interface LessonEntry {
  lessonId: string;
  lessonToken: string;
  bearer: string;
  activePresentationId: string;
  presentation: Presentation | null;
}

export interface AnswerResult {
  code: number;
  message: string;
}

export interface GeoState {
  active: boolean;
  centerLat: number;
  centerLng: number;
  radius: number;
  endMs: number;
  message: string;
}

export interface GeoResponse {
  status: number;
  code: number;
  message: string;
}

export interface QrInfo {
  token: string;
  image: string;
}

export interface ProfileInfo {
  uid: string;
  name: string;
  school: string;
}

export interface LoginResult {
  cookie: string;
  uid: string;
  name: string;
  school: string;
}

/** 接口返回的通用外壳。 */
export interface ApiEnvelope {
  code: number;
  msg: string;
  message: string;
  data: Object;
}

export interface CheckinData {
  lessonToken: string;
  lesson_token: string;
}

export interface CheckinEnvelope {
  code: number;
  msg: string;
  message: string;
  data: CheckinData;
}

export interface LessonRow {
  lessonId: string;
  lesson_id: string;
  courseName: string;
  className: string;
  classroomName: string;
}

export interface LessonListData {
  onLessonClassrooms: LessonRow[];
  on_lesson_classrooms: LessonRow[];
}

export interface LessonListEnvelope {
  code: number;
  msg: string;
  data: LessonListData;
}

export interface UserData {
  id: string;
  user_id: string;
  name: string;
  nickname: string;
  school: Object;
}

export interface UserEnvelope {
  code: number;
  data: UserData;
}

export interface SlideRow {
  Cover: string;
  cover: string;
  cover_url: string;
  index: number;
  lessonSlideID: string;
  lessonSlideId: string;
  id: string;
  slide_id: string;
  Problem: Object;
  problem: Object;
  problemData: Object;
}

export interface PresentationData {
  title: string;
  Title: string;
  slides: SlideRow[];
  Slides: SlideRow[];
}

export interface PresentationEnvelope {
  code: number;
  data: PresentationData;
}

export interface ProblemNode {
  ProblemID: string;
  problemID: string;
  problemId: string;
  problemid: string;
  prob: string;
  id: string;
  Limit: number;
  limit: number;
  Type: string;
  type: string;
  problemType: string;
  problemtype: string;
  Body: string;
  body: string;
  Content: string;
  content: string;
  Title: string;
  title: string;
  Dt: number;
  dt: number;
  Timestamp: number;
  options: ProblemOption[];
  Options: ProblemOption[];
  Bullets: Object[];
  bullets: Object[];
}

export interface QrData {
  token: string;
  qrImage: string;
  qr_image: string;
}

export interface QrEnvelope {
  code: number;
  data: QrData;
}
